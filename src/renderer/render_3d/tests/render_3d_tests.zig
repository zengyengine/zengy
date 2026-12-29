//! 3D Renderer Foundation Tests (`src/renderer/render_3d/tests/render_3d_tests.zig`).
//!
//! Validates Phase 13 `official.render.3d`: `.render_extract` mesh draw extraction
//! when an active `Camera3D` exists, and zero extraction when no camera is active.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const scene = @import("scene");
const camera = @import("camera");
const assets = @import("assets");
const render_3d = @import("render_3d");
const prism = @import("prism");
const pbr = render_3d.pbr;

const ImportedSceneMarker = struct { stable_id_hash: u64, game_kind_hash: u64 };
const MetadataImportState = struct { count: usize = 0 };

fn importSceneMarker(
    context: ?*anyopaque,
    world: *engine.World,
    entity: engine.EntityHandle,
    imported: render_3d.NodeMetadataImport,
) anyerror!void {
    const state: *MetadataImportState = @ptrCast(@alignCast(context.?));
    const stable_id = imported.stable_id orelse return error.MissingStableNodeId;
    const extras_json = imported.node.extras_json orelse return error.MissingPreservedExtras;
    const expected_game_kind = if (std.mem.eql(u8, stable_id, "village.house.root"))
        "house"
    else if (std.mem.eql(u8, stable_id, "village.house.door"))
        "door"
    else if (std.mem.eql(u8, stable_id, "village.house.collider"))
        "collision-proxy"
    else
        "tree";
    const expected_extras = try std.fmt.allocPrint(testing.allocator, "\"kind\":\"{s}\"", .{expected_game_kind});
    defer testing.allocator.free(expected_extras);
    if (std.mem.indexOf(u8, extras_json, expected_extras) == null) return error.GameExtrasNotPreserved;
    _ = try world.registerComponent(ImportedSceneMarker);
    try world.set(entity, ImportedSceneMarker, .{
        .stable_id_hash = std.hash.Wyhash.hash(0, stable_id),
        .game_kind_hash = std.hash.Wyhash.hash(0, expected_game_kind),
    });
    state.count += 1;
}

test "Transform3D applies all three Euler axes" {
    const matrix = (render_3d.Transform3D{ .rotation_euler = .{ 0, 0, std.math.pi / 2.0 } }).toModelMatrix();
    try testing.expectApproxEqAbs(@as(f32, 0), matrix.m[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), matrix.m[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -1), matrix.m[4], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), matrix.m[5], 1e-5);
}

const ExtractedCameraCapture = struct {
    frames: usize = 0,
    ended: usize = 0,
    camera_keys: [4]u64 = @splat(0),
    origins: [4][2]u32 = @splat(.{ 0, 0 }),
    sizes: [4][2]u32 = @splat(.{ 0, 0 }),

    fn begin(raw: *anyopaque, data: *const pbr.ExtractedPbrFrame) anyerror!void {
        const self: *ExtractedCameraCapture = @ptrCast(@alignCast(raw));
        const i = self.frames;
        self.camera_keys[i] = data.camera_key;
        self.origins[i] = data.viewport_origin;
        self.sizes[i] = data.viewport_size;
        self.frames += 1;
    }

    fn submit(_: *anyopaque, _: u64, _: u64, _: [16]f32, _: [16]f32, _: pbr.StandardMaterial, _: [4]f32) anyerror!void {}

    fn end(raw: *anyopaque) anyerror!void {
        const self: *ExtractedCameraCapture = @ptrCast(@alignCast(raw));
        self.ended += 1;
    }

    fn vtable(self: *ExtractedCameraCapture) pbr.PbrBackendVTable {
        return .{ .ctx = self, .beginPbrFrame = begin, .submitLitMesh = submit, .endPbrFrame = end };
    }
};

test "correlated GGX white furnace stays within the energy bound" {
    const sample_count = 16_384;
    for ([_]f32{ 0.045, 0.1, 0.25, 0.5, 0.8, 1.0 }) |roughness| {
        for ([_]f32{ 0.1, 0.35, 0.7, 1.0 }) |ndotv| {
            const reflectance = render_3d.brdf_math.whiteFurnaceReflectance(roughness, ndotv, sample_count);
            try testing.expect(std.math.isFinite(reflectance));
            try testing.expect(reflectance > 0.0 and reflectance <= 1.02);
        }
    }
    try testing.expectApproxEqAbs(@as(f32, 1.0), render_3d.brdf_math.whiteFurnaceReflectance(0.045, 1.0, sample_count), 0.015);
    try testing.expectApproxEqAbs(@as(f32, 0.9158), render_3d.brdf_math.whiteFurnaceReflectance(0.5, 1.0, sample_count), 0.015);
    try testing.expectApproxEqAbs(@as(f32, 0.3069), render_3d.brdf_math.whiteFurnaceReflectance(1.0, 1.0, sample_count), 0.015);
}

test "layered diffuse white furnace accounts for both Fresnel crossings" {
    const sample_count = 16_384;
    for ([_]f32{ 0.0, 0.04, 0.2, 0.8, 1.0 }) |f0| {
        for ([_]f32{ 0.05, 0.25, 0.5, 0.75, 1.0 }) |ndotv| {
            const reflectance = render_3d.brdf_math.layeredDiffuseWhiteFurnaceReflectance(f0, ndotv, 0.0, sample_count);
            try testing.expect(std.math.isFinite(reflectance));
            try testing.expect(reflectance >= 0.0 and reflectance <= 1.0);
        }
    }
    try testing.expectEqual(@as(f32, 0.0), render_3d.brdf_math.layeredDiffuseWhiteFurnaceReflectance(0.04, 1.0, 1.0, sample_count));
    try testing.expectEqual(@as(f32, 0.0), render_3d.brdf_math.layeredDiffuseWhiteFurnaceReflectance(1.0, 0.5, 0.0, sample_count));
    try testing.expect(render_3d.brdf_math.layeredDiffuseWhiteFurnaceReflectance(0.04, 0.05, 0.0, sample_count) <
        render_3d.brdf_math.layeredDiffuseWhiteFurnaceReflectance(0.04, 1.0, 0.0, sample_count));
}

test "GGX reflection samples below the surface or with non-finite values are rejected" {
    try testing.expect(render_3d.brdf_math.validReflectionSample(.{ 0, 1, 0 }, .{ 0, 1, 0 }));
    try testing.expect(!render_3d.brdf_math.validReflectionSample(.{ 0, -0.01, 1 }, .{ 0, 1, 0 }));
    try testing.expect(!render_3d.brdf_math.validReflectionSample(.{ std.math.nan(f32), 1, 0 }, .{ 0, 1, 0 }));
    try testing.expect(!render_3d.brdf_math.validReflectionSample(.{ 0, 1, 0 }, .{ 0, std.math.inf(f32), 0 }));
}

test "Render3DService extracts meshes during render_extract when camera is active" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{});
    try app.world.set(cam, camera.Projection, .{ .perspective = .{ .fov_rad = 75.0 * (std.math.pi / 180.0) } });

    const mesh1 = try app.world.spawn();
    try app.world.set(mesh1, render_3d.Transform3D, .{ .position = .{ 1, 2, 3 } });
    try app.world.set(mesh1, render_3d.MeshRef, .{ .mesh_asset = 101, .material_id = 7 });

    const mesh2 = try app.world.spawn();
    try app.world.set(mesh2, render_3d.Transform3D, .{ .position = .{ -4, 0, 8 } });
    try app.world.set(mesh2, render_3d.MeshRef, .{ .mesh_asset = 202, .material_id = 9 });

    try app.initialize();
    try app.tick(1.0 / 60.0);

    const r3d = app.resources.get(render_3d.Render3DService).?;
    try testing.expectEqual(@as(usize, 1), r3d.active_cameras);
    try testing.expectEqual(@as(usize, 2), r3d.drawCount());

    app.shutdown();
}

test "Render3D frustum culling culls meshes behind Camera3D" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{});
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    const visible_e = try app.world.spawn();
    try app.world.set(visible_e, render_3d.Transform3D, .{ .position = .{ 0, 0, 0 } });
    try app.world.set(visible_e, render_3d.MeshRef, .{ .mesh_asset = 1, .bounds_radius = 1.0 });

    const behind_e = try app.world.spawn();
    try app.world.set(behind_e, render_3d.Transform3D, .{ .position = .{ 0, 0, 20 } });
    try app.world.set(behind_e, render_3d.MeshRef, .{ .mesh_asset = 2, .bounds_radius = 1.0 });

    try app.initialize();
    try app.tick(1.0 / 60.0);

    const r3d = app.resources.get(render_3d.Render3DService).?;
    try testing.expectEqual(@as(usize, 1), r3d.drawCount());
    try testing.expectEqual(@as(usize, 1), r3d.culled_count);
}

test "gltf.loadGltfFromMemory parses embedded base64 glTF 2.0 triangle" {
    // 3 vertices (vec3 f32) = 36 bytes + 3 u16 indices = 6 bytes -> 42 bytes total.
    var raw: [42]u8 = @splat(0);
    const coords = [_]f32{ 0, 1, 0, -1, -1, 0, 1, -1, 0 };
    for (coords, 0..) |f, i| {
        std.mem.writeInt(u32, raw[i * 4 ..][0..4], @bitCast(f), .little);
    }
    std.mem.writeInt(u16, raw[36..38], 0, .little);
    std.mem.writeInt(u16, raw[38..40], 1, .little);
    std.mem.writeInt(u16, raw[40..42], 2, .little);

    var b64_buf: [128]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&b64_buf, &raw);

    const gltf_json = try std.fmt.allocPrint(testing.allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "buffers": [{{ "uri": "data:application/octet-stream;base64,{s}", "byteLength": 42 }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 36, "byteLength": 6 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR" }}
        \\  ],
        \\  "meshes": [{{ "primitives": [{{ "attributes": {{ "POSITION": 0 }}, "indices": 1 }}] }}]
        \\}}
    , .{b64});
    defer testing.allocator.free(gltf_json);

    var mesh = try render_3d.gltf.loadGltfFromMemory(testing.allocator, gltf_json, null);
    defer mesh.deinit();

    try testing.expectEqual(@as(usize, 3), mesh.vertices.len);
    try testing.expectEqual(@as(usize, 3), mesh.indices.len);
    try testing.expectEqual(@as(f32, 1.0), mesh.vertices[0].y);
    try testing.expect(mesh.bounds_radius > 1.0);
}

test "Render3D extracts and submits each active camera view and applies bounds_offset during culling" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());

    const low_cam = try app.world.spawn();
    try app.world.set(low_cam, camera.Camera, .{ .order = 1, .viewport = .{ .physical_position = .{ 0, 0 }, .physical_size = .{ 640, 720 } } });
    try app.world.set(low_cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(low_cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 500 }, .{ 0, 0, 490 }, .{ 0, 1, 0 }));
    const high_cam = try app.world.spawn();
    try app.world.set(high_cam, camera.Camera, .{ .order = 10, .viewport = .{ .physical_position = .{ 640, 0 }, .physical_size = .{ 640, 720 } } });
    try app.world.set(high_cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(high_cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    // Pivot is behind the camera (+20), but bounds_offset places sphere at origin (0,0,0) -> visible!
    const offset_mesh = try app.world.spawn();
    try app.world.set(offset_mesh, render_3d.Transform3D, .{ .position = .{ 0, 0, 20 } });
    try app.world.set(offset_mesh, render_3d.MeshRef, .{
        .mesh_asset = 1,
        .bounds_radius = 1.0,
        .bounds_offset = .{ 0, 0, -20 },
    });

    try app.initialize();
    var capture = ExtractedCameraCapture{};
    app.resources.get(render_3d.Render3DService).?.setPbrBackend(capture.vtable());
    try app.tick(1.0 / 60.0);

    const r3d = app.resources.get(render_3d.Render3DService).?;
    try testing.expectEqual(@as(usize, 2), r3d.active_cameras);
    try testing.expectEqual(@as(usize, 1), r3d.drawCount());
    try testing.expectEqual(@as(usize, 0), r3d.culled_count);
    try testing.expectEqual(@as(usize, 2), capture.frames);
    try testing.expectEqual(@as(usize, 2), capture.ended);
    try testing.expectEqual(@as(u64, @bitCast(low_cam)), capture.camera_keys[0]);
    try testing.expectEqual(@as(u64, @bitCast(high_cam)), capture.camera_keys[1]);
    try testing.expectEqual([2]u32{ 0, 0 }, capture.origins[0]);
    try testing.expectEqual([2]u32{ 640, 0 }, capture.origins[1]);
    try testing.expectEqual([2]u32{ 640, 720 }, capture.sizes[0]);
    try testing.expectEqual([2]u32{ 640, 720 }, capture.sizes[1]);
}

test "Render3D extracts hierarchical LocalTransform3D / GlobalTransform3D meshes" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());
    try app.initialize();

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{});
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 10 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    const parent = try app.world.spawn();
    try app.world.set(parent, scene.incremental.LocalTransform3D, .{ .translation = .{ 2, 0, 0 } });
    try app.world.set(parent, scene.incremental.GlobalTransform3D, .{});

    const child = try app.world.spawn();
    try app.world.set(child, scene.incremental.LocalTransform3D, .{ .translation = .{ 1, 3, -2 } });
    try app.world.set(child, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(child, render_3d.MeshRef, .{ .mesh_asset = 77, .bounds_radius = 1.0 });
    try scene.graph.reparent(&app.world, child, parent, .{});

    try app.tick(1.0 / 60.0);

    const r3d = app.resources.get(render_3d.Render3DService).?;
    try testing.expectEqual(@as(usize, 1), r3d.drawCount());
    const draw = r3d.extracted_draws.items[0];
    try testing.expectApproxEqAbs(@as(f32, 3.0), draw.position[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 3.0), draw.position[1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -2.0), draw.position[2], 1e-4);
}

test "Phase 1 PBR: MaterialRegistry, lights, SkyEnvironment, PostProcessSettings, and mock PbrBackendVTable" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(scene.module());
    try app.registerModule(render_3d.module());
    try app.initialize();

    const MockPbr = struct {
        began: bool = false,
        ended: bool = false,
        submitted: usize = 0,
        last_metallic: f32 = 0.0,
        last_dir_lights: usize = 0,
        last_point_lights: usize = 0,
        last_spot_lights: usize = 0,
        last_auto_exposure: bool = false,
        last_tonemap: render_3d.pbr.TonemapMode = .none,

        fn begin(raw: *anyopaque, frame: *const render_3d.pbr.ExtractedPbrFrame) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.began = true;
            self.last_dir_lights = frame.directional_lights.len;
            self.last_point_lights = frame.point_lights.len;
            self.last_spot_lights = frame.spot_lights.len;
            self.last_auto_exposure = frame.post_process.auto_exposure.enabled;
            self.last_tonemap = frame.post_process.tonemap_mode;
        }
        fn submit(
            raw: *anyopaque,
            _: u64,
            _: u64,
            _: [16]f32,
            _: [16]f32,
            mat: render_3d.pbr.StandardMaterial,
            _: [4]f32,
        ) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.submitted += 1;
            self.last_metallic = mat.metallic;
        }
        fn end(raw: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.ended = true;
        }
    };

    var mock = MockPbr{};
    const r3d = app.resources.get(render_3d.Render3DService).?;
    r3d.setPbrBackend(.{
        .ctx = &mock,
        .beginPbrFrame = MockPbr.begin,
        .submitLitMesh = MockPbr.submit,
        .endPbrFrame = MockPbr.end,
    });

    const mats = app.resources.get(render_3d.pbr.MaterialRegistry).?;
    const gold = try mats.add(.{
        .base_color = .{ 1.0, 0.82, 0.35, 1.0 },
        .metallic = 0.95,
        .roughness = 0.2,
    });

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{});
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 2, 6 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    try app.world.set(cam, render_3d.pbr.PostProcessSettings, .{
        .auto_exposure = .{ .enabled = true, .min_ev100 = -3.0, .max_ev100 = 7.0 },
        .tonemap_mode = .agx,
        .tonemap_look = .punchy,
    });

    const sun = try app.world.spawn();
    try app.world.set(sun, render_3d.pbr.DirectionalLight, .{ .illuminance_lux = 50_000.0 });

    const pt = try app.world.spawn();
    try app.world.set(pt, render_3d.Transform3D, .{ .position = .{ 2, 3, 1 } });
    try app.world.set(pt, render_3d.pbr.PointLight, .{ .intensity_lumens = 1500.0 });

    const sp = try app.world.spawn();
    try app.world.set(sp, render_3d.Transform3D, .{ .position = .{ -2, 4, 2 } });
    try app.world.set(sp, render_3d.pbr.SpotLight, .{});

    const mesh_e = try app.world.spawn();
    try app.world.set(mesh_e, render_3d.Transform3D, .{ .position = .{ 0, 0, 0 } });
    try app.world.set(mesh_e, render_3d.MeshRef, .{ .mesh_asset = 42, .material_handle = gold });

    try app.tick(1.0 / 60.0);

    try testing.expect(mock.began);
    try testing.expect(mock.ended);
    try testing.expectEqual(@as(usize, 1), mock.submitted);
    try testing.expectApproxEqAbs(@as(f32, 0.95), mock.last_metallic, 1e-5);
    try testing.expectEqual(@as(usize, 1), mock.last_dir_lights);
    try testing.expectEqual(@as(usize, 1), mock.last_point_lights);
    try testing.expectEqual(@as(usize, 1), mock.last_spot_lights);
    try testing.expect(mock.last_auto_exposure);
    try testing.expectEqual(render_3d.pbr.TonemapMode.agx, mock.last_tonemap);

    try testing.expect(mats.remove(gold));
    try testing.expect(mats.getConst(gold) == null);
}

test "Phase 1 IBL: SH9 diffuse projection, prefiltered mip chain, and BRDF LUT" {
    const sky = render_3d.pbr.SkyEnvironment{};
    const env = try render_3d.ibl.generateProceduralEquirectSky(
        testing.allocator,
        sky,
        .{ 0.4, 0.8, 0.4 },
        .{ 1, 1, 1 },
        1.0,
        32,
        16,
    );
    defer testing.allocator.free(env);

    const sh = render_3d.ibl.projectSkyDiffuse(env, 32, 16);
    const up_irr = render_3d.ibl.evaluateSkyDiffuse(&sh, .{ 0, 1, 0 });
    const down_irr = render_3d.ibl.evaluateSkyDiffuse(&sh, .{ 0, -1, 0 });
    try testing.expect(up_irr[2] > down_irr[2]);

    const mips = try render_3d.ibl.buildPrefilteredEnvMips(testing.allocator, env, 32, 16, 4);
    defer {
        for (mips) |m| testing.allocator.free(m);
        testing.allocator.free(mips);
    }
    try testing.expectEqual(@as(usize, 4), mips.len);
    try testing.expectEqual(@as(usize, 32 * 16), mips[0].len);

    const lut = try render_3d.ibl.generateBrdfLutRgba8(testing.allocator, 32);
    defer testing.allocator.free(lut);
    try testing.expectEqual(@as(usize, 32 * 32 * 4), lut.len);
}

test "Phase 3 atmosphere: physical sky is finite and separates the sun disc from diffuse SH" {
    const physical = render_3d.pbr.SkyEnvironment{
        .kind = .physical,
        .sun_disk = .high_quality,
        .observer_altitude_m = 1_500.0,
    };
    const with_sun = try render_3d.ibl.generatePhysicalAtmosphereEquirectSky(
        testing.allocator,
        physical,
        .{ 0.2, 0.95, 0.2 },
        .{ 1.0, 0.92, 0.8 },
        2.4,
        32,
        16,
        true,
    );
    defer testing.allocator.free(with_sun);
    const without_disc = try render_3d.ibl.generatePhysicalAtmosphereEquirectSky(
        testing.allocator,
        physical,
        .{ 0.2, 0.95, 0.2 },
        .{ 1.0, 0.92, 0.8 },
        2.4,
        32,
        16,
        false,
    );
    defer testing.allocator.free(without_disc);
    const sliced = try testing.allocator.alloc([4]f32, with_sun.len);
    defer testing.allocator.free(sliced);
    @memset(sliced, .{ 0, 0, 0, 0 });
    render_3d.ibl.fillPhysicalAtmosphereEquirectSky(sliced, physical, .{ 0.2, 0.95, 0.2 }, .{ 1.0, 0.92, 0.8 }, 2.4, 32, 16, 0, 8, true);
    render_3d.ibl.fillPhysicalAtmosphereEquirectSky(sliced, physical, .{ 0.2, 0.95, 0.2 }, .{ 1.0, 0.92, 0.8 }, 2.4, 32, 16, 8, 16, true);

    var disc_difference: f32 = 0.0;
    for (with_sun, without_disc, sliced) |a, b, c| {
        for (0..3) |channel| {
            try testing.expect(std.math.isFinite(a[channel]) and a[channel] >= 0.0);
            disc_difference += @abs(a[channel] - b[channel]);
            try testing.expectApproxEqAbs(a[channel], c[channel], 1e-6);
        }
    }
    try testing.expect(disc_difference > 0.0);
    const sh = render_3d.ibl.projectSkyDiffuse(without_disc, 32, 16);
    const zenith = render_3d.ibl.evaluateSkyDiffuse(&sh, .{ 0, 1, 0 });
    try testing.expect(zenith[0] > 0.0 and zenith[2] > 0.0);
}

test "physical atmosphere uses per-view scattering phase and blocks sunlight behind the planet" {
    const night = try render_3d.ibl.generatePhysicalAtmosphereEquirectSky(
        testing.allocator,
        .{ .kind = .physical, .sun_disk = .none, .observer_altitude_m = 1_500.0 },
        .{ 0, -1, 0 },
        .{ 1, 1, 1 },
        10_000.0,
        8,
        2,
        false,
    );
    defer testing.allocator.free(night);
    for (night[0..8]) |pixel| {
        try testing.expectEqual(@as(f32, 0.0), pixel[0]);
        try testing.expectEqual(@as(f32, 0.0), pixel[1]);
        try testing.expectEqual(@as(f32, 0.0), pixel[2]);
    }
}

test "physical atmosphere tracks sun azimuth and scales with light intensity" {
    const sky = render_3d.pbr.SkyEnvironment{
        .kind = .physical,
        .sun_disk = .high_quality,
        .sun_size = 0.16,
        .observer_altitude_m = 1_500.0,
    };
    const sun_forward = try render_3d.ibl.generatePhysicalAtmosphereEquirectSky(
        testing.allocator,
        sky,
        .{ 0.0, 0.86, -0.51 },
        .{ 1.0, 0.92, 0.8 },
        1.0,
        64,
        32,
        true,
    );
    defer testing.allocator.free(sun_forward);
    const sun_rotated = try render_3d.ibl.generatePhysicalAtmosphereEquirectSky(
        testing.allocator,
        sky,
        .{ 0.51, 0.86, 0.0 },
        .{ 1.0, 0.92, 0.8 },
        1.0,
        64,
        32,
        true,
    );
    defer testing.allocator.free(sun_rotated);
    const brighter = try render_3d.ibl.generatePhysicalAtmosphereEquirectSky(
        testing.allocator,
        sky,
        .{ 0.0, 0.86, -0.51 },
        .{ 1.0, 0.92, 0.8 },
        2.0,
        64,
        32,
        true,
    );
    defer testing.allocator.free(brighter);

    const brightestColumn = struct {
        fn find(pixels: []const [4]f32, width: usize, height: usize) usize {
            var best_column: usize = 0;
            var best_luminance: f32 = -1.0;
            for (0..width) |x| {
                var column_luminance: f32 = 0.0;
                for (0..height) |y| {
                    const px = pixels[y * width + x];
                    column_luminance += px[0] * 0.2126 + px[1] * 0.7152 + px[2] * 0.0722;
                }
                if (column_luminance > best_luminance) {
                    best_luminance = column_luminance;
                    best_column = x;
                }
            }
            return best_column;
        }
    }.find;
    const forward_column = brightestColumn(sun_forward, 64, 32);
    const rotated_column = brightestColumn(sun_rotated, 64, 32);
    try testing.expectEqual(@as(usize, 16), (rotated_column + 64 - forward_column) % 64);

    // The atmosphere's scattering and sun disc are both proportional to sun intensity.
    const sun_pixel = 5 * 64 + forward_column;
    const dim_luminance = sun_forward[sun_pixel][0] * 0.2126 + sun_forward[sun_pixel][1] * 0.7152 + sun_forward[sun_pixel][2] * 0.0722;
    const bright_luminance = brighter[sun_pixel][0] * 0.2126 + brighter[sun_pixel][1] * 0.7152 + brighter[sun_pixel][2] * 0.0722;
    try testing.expect(dim_luminance > 0.0);
    try testing.expectApproxEqRel(dim_luminance * 2.0, bright_luminance, 1e-5);
}

test "Phase 1 CSM: exponential cascade bounds" {
    const b = render_3d.pbr.calculateCascadeBounds(.{
        .cascade_count = 4,
        .first_cascade_far_bound = 10.0,
        .maximum_distance = 120.0,
    });
    try testing.expectApproxEqAbs(@as(f32, 10.0), b[0], 1e-4);
    try testing.expect(b[1] > b[0] and b[2] > b[1]);
    try testing.expectApproxEqAbs(@as(f32, 120.0), b[3], 1e-3);
}

test "Phase 2/3 Lighting: Clustered Forward+ assignment, RectLight, and ReflectionProbe" {
    const view = render_3d.math3d.Mat4.lookAt(.{ .x = 0, .y = 2, .z = 10 }, .{ .x = 0, .y = 2, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 });
    const proj = render_3d.math3d.Mat4.perspective(std.math.pi / 3.0, 16.0 / 9.0, 0.1, 200.0);

    const pts = [_]render_3d.pbr.ExtractedPointLight{
        .{ .position = .{ 0, 2, 0 }, .color = .{ 1, 0.5, 0.2 }, .intensity_lumens = 1200, .range = 8, .radius = 0.1, .shadows_enabled = false },
    };
    const spots = [_]render_3d.pbr.ExtractedSpotLight{
        .{ .position = .{ -2, 4, 2 }, .direction = .{ 0, -1, 0 }, .color = .{ 0.3, 0.7, 1 }, .intensity_lumens = 1500, .range = 12, .inner_angle_rad = 0.3, .outer_angle_rad = 0.6, .shadows_enabled = true },
    };
    const rects = [_]render_3d.pbr.ExtractedRectLight{
        .{ .position = .{ 2, 2, 0 }, .direction = .{ 0, 0, 1 }, .right = .{ 1, 0, 0 }, .up = .{ 0, 1, 0 }, .color = .{ 1, 1, 1 }, .intensity_lumens = 1800, .half_extents = .{ 1.2, 0.6 }, .range = 10, .two_sided = false },
    };

    var built = try render_3d.cluster.buildClusters(
        testing.allocator,
        view.m,
        proj.m,
        0.1,
        200.0,
        &pts,
        &spots,
        &rects,
    );
    defer built.deinit(testing.allocator);

    try testing.expectEqual(render_3d.cluster.CLUSTER_COUNT, built.entries.len);
    var assigned_points: usize = 0;
    var assigned_rects: usize = 0;
    for (built.entries) |e| {
        assigned_points += e.point_packed & 0xFF;
        assigned_rects += e.rect_packed & 0xFF;
    }
    try testing.expect(assigned_points > 0);
    try testing.expect(assigned_rects > 0);
}

test "Forward+ perspectiveNearFar recovers the planes of a camera-layout projection" {
    // Same layout as camera.zig PerspectiveProjection: column-major, depth in [0, 1], -1 in row 3 col 2.
    const n: f32 = 0.5;
    const f: f32 = 50.0;
    const inv = 1.0 / (n - f);
    var m: [16]f32 = @splat(0);
    m[0] = 1.0;
    m[5] = 1.0;
    m[10] = f * inv;
    m[11] = -1.0;
    m[14] = n * f * inv;
    const nf = render_3d.cluster.perspectiveNearFar(m) orelse return error.TestUnexpectedResult;
    try testing.expectApproxEqRel(n, nf.near, 1e-4);
    try testing.expectApproxEqRel(f, nf.far, 1e-4);
    const perspective_depth = render_3d.cluster.depthProjection(m) orelse return error.TestUnexpectedResult;
    try testing.expect(!perspective_depth.orthographic);

    // Orthographic projections have no perspective row and must not be interpreted as one.
    m[11] = 0.0;
    try testing.expect(render_3d.cluster.perspectiveNearFar(m) == null);
    const ortho_near: f32 = -10.0;
    const ortho_far: f32 = 100.0;
    m[10] = -1.0 / (ortho_far - ortho_near);
    m[14] = -ortho_near / (ortho_far - ortho_near);
    const orthographic_depth = render_3d.cluster.depthProjection(m) orelse return error.TestUnexpectedResult;
    try testing.expect(orthographic_depth.orthographic);
    try testing.expectApproxEqRel(ortho_near, orthographic_depth.near, 1e-4);
    try testing.expectApproxEqRel(ortho_far, orthographic_depth.far, 1e-4);
}

test "Forward+ budget is shared fairly when every cluster is over the limit" {
    const view = render_3d.math3d.Mat4.identity();
    // A camera-layout perspective matrix (near 0.1, far 200) so the planes match the default range.
    const proj = render_3d.math3d.Mat4.perspective(std.math.pi / 3.0, 16.0 / 9.0, 0.1, 200.0);

    // Range 1000 around the camera: every light covers the whole frustum, so each cluster gets all 300 lights.
    var pts: [300]render_3d.pbr.ExtractedPointLight = undefined;
    for (&pts) |*p| p.* = .{ .position = .{ 0, 0, 0 }, .color = .{ 1, 1, 1 }, .intensity_lumens = 100, .range = 1000, .radius = 0.1, .shadows_enabled = false };

    var built = try render_3d.cluster.buildClusters(testing.allocator, view.m, proj.m, 0.1, 200.0, &pts, &.{}, &.{});
    defer built.deinit(testing.allocator);

    const cluster_count = render_3d.cluster.CLUSTER_COUNT;
    var min_count: u32 = std.math.maxInt(u32);
    var max_count: u32 = 0;
    for (built.entries) |e| {
        const count = e.point_packed & 0xFF;
        min_count = @min(min_count, count);
        max_count = @max(max_count, count);
    }
    // 65536 / 3456 = 18.96: every cluster keeps 18 or 19 refs, so no cluster is starved.
    try testing.expect(min_count >= 18);
    try testing.expect(max_count <= 19);
    try testing.expectEqual(@as(usize, render_3d.cluster.MAX_CLUSTER_INDICES), built.indices.len);
    // Every reference beyond the budget is reported, not silently discarded.
    const raw_refs: u32 = @intCast(cluster_count * 300);
    try testing.expectEqual(raw_refs - render_3d.cluster.MAX_CLUSTER_INDICES, built.dropped_refs);
}

test "Forward+ rejects lights whose footprint lies entirely off screen" {
    const view = render_3d.math3d.Mat4.lookAt(.{ .x = 0, .y = 2, .z = 10 }, .{ .x = 0, .y = 2, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 });
    const proj = render_3d.math3d.Mat4.perspective(std.math.pi / 3.0, 16.0 / 9.0, 0.1, 200.0);

    // Far to the side of the frustum: the sphere is in front of the camera but well outside the screen.
    const pts = [_]render_3d.pbr.ExtractedPointLight{
        .{ .position = .{ 1000, 2, 0 }, .color = .{ 1, 1, 1 }, .intensity_lumens = 100, .range = 1, .radius = 0.1, .shadows_enabled = false },
    };
    var built = try render_3d.cluster.buildClusters(testing.allocator, view.m, proj.m, 0.1, 200.0, &pts, &.{}, &.{});
    defer built.deinit(testing.allocator);

    var refs: u32 = 0;
    for (built.entries) |e| refs += e.point_packed & 0xFF;
    try testing.expectEqual(@as(u32, 0), refs);
    try testing.expectEqual(@as(u32, 0), built.dropped_refs);
}

test "Forward+ scratch buffers are reused across frames with identical results" {
    const allocator = testing.allocator;
    const view = render_3d.math3d.Mat4.lookAt(.{ .x = 0, .y = 2, .z = 10 }, .{ .x = 0, .y = 2, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 });
    const proj = render_3d.math3d.Mat4.perspective(std.math.pi / 3.0, 16.0 / 9.0, 0.1, 200.0);
    const pts = [_]render_3d.pbr.ExtractedPointLight{
        .{ .position = .{ 0, 2, 0 }, .color = .{ 1, 1, 1 }, .intensity_lumens = 100, .range = 8, .radius = 0.1, .shadows_enabled = false },
    };

    var scratch: render_3d.cluster.ClusterScratch = .{};
    defer scratch.deinit(allocator);
    const first = try render_3d.cluster.buildClustersInto(&scratch, allocator, view.m, proj.m, 0.1, 200.0, &pts, &.{}, &.{});
    const first_refs = first.indices.len;
    const second = try render_3d.cluster.buildClustersInto(&scratch, allocator, view.m, proj.m, 0.1, 200.0, &pts, &.{}, &.{});
    try testing.expectEqual(first_refs, second.indices.len);
    try testing.expectEqual(first.entries[100].point_packed, second.entries[100].point_packed);
}

test "IBL HDRI rotation shifts equirect columns along +u and wraps around" {
    var px = [_][4]f32{
        .{ 0, 0, 0, 1 }, .{ 1, 0, 0, 1 }, .{ 2, 0, 0, 1 }, .{ 3, 0, 0, 1 },
    };
    try render_3d.ibl.rotateEquirectColumns(testing.allocator, &px, 4, 1, 0.25);
    // out(u) = in(u + 0.25): one column to the left, wrapping the first column to the end.
    try testing.expectApproxEqAbs(@as(f32, 1), px[0][0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 2), px[1][0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 3), px[2][0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), px[3][0], 1e-6);

    // A full turn (or zero) leaves the image unchanged.
    try render_3d.ibl.rotateEquirectColumns(testing.allocator, &px, 4, 1, 1.0);
    try testing.expectApproxEqAbs(@as(f32, 1), px[0][0], 1e-6);
}

test "IBL per-level prefilter matches the whole-chain build and mip sizes follow the chain" {
    const w: u32 = 16;
    const h: u32 = 8;
    const levels: u32 = 3;
    var base: [w * h][4]f32 = undefined;
    for (&base, 0..) |*p, i| {
        const f: f32 = @floatFromInt(i);
        p.* = .{ f * 0.01, 1.0 - f * 0.005, 0.25, 1.0 };
    }
    const chain = try render_3d.ibl.buildPrefilteredEnvMips(testing.allocator, &base, w, h, levels);
    defer {
        for (chain) |m| testing.allocator.free(m);
        testing.allocator.free(chain);
    }
    for (1..levels) |lvl| {
        const one = try render_3d.ibl.buildPrefilteredEnvMipLevel(testing.allocator, &base, w, h, levels, @intCast(lvl));
        defer testing.allocator.free(one);
        const size = render_3d.ibl.envMipSize(w, h, @intCast(lvl));
        try testing.expectEqual(@as(usize, size[0]) * size[1], one.len);
        try testing.expectEqual(chain[lvl].len, one.len);
        for (one, chain[lvl]) |a, b| {
            for (0..4) |ch| try testing.expectEqual(b[ch], a[ch]);
        }
    }
    try testing.expectEqual([2]u32{ 16, 8 }, render_3d.ibl.envMipSize(w, h, 0));
    try testing.expectEqual([2]u32{ 4, 2 }, render_3d.ibl.envMipSize(w, h, 2));
}

test "RenderQuality defaults keep the established rendering path" {
    const q = render_3d.pbr.RenderQuality{};
    try testing.expect(!q.reuse_depth_prepass);
    try testing.expectEqual(render_3d.pbr.IblRebuildBudget.unlimited, q.ibl_rebuild_budget);
}

test "layer masks: lights default to every layer, meshes to layer 0, and overlap needs a shared bit" {
    const pbr_local = render_3d.pbr;
    const light = pbr_local.PointLight{};
    try testing.expect(pbr_local.layersOverlap(light.layers, (pbr_local.RenderLayers{}).mask));
    try testing.expect(!pbr_local.layersOverlap(0b10, 0b01));
    try testing.expect(pbr_local.layersOverlap(0b11, 0b10));
    // Bits above the 24 usable layers never match.
    try testing.expect(!pbr_local.layersOverlap(0xFF00_0000, 0xFF00_0000));
    try testing.expectEqual(@as(u32, 0x00FF_FFFF), pbr_local.ALL_LAYERS);
}

fn appendF32(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: f32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, @bitCast(v), .little);
    try list.appendSlice(allocator, &buf);
}

fn appendU16(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, v, .little);
    try list.appendSlice(allocator, &buf);
}

fn appendU32(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    try list.appendSlice(allocator, &buf);
}

fn buildTestCharacterGlb(allocator: std.mem.Allocator) ![]u8 {
    return buildTestCharacterGlbWithImageByte(allocator, 0x89);
}

fn buildTestCharacterGlbWithImageByte(allocator: std.mem.Allocator, image_first_byte: u8) ![]u8 {
    return buildTestCharacterGlbVariant(allocator, image_first_byte, "Idle");
}

fn buildTestCharacterGlbVariant(allocator: std.mem.Allocator, image_first_byte: u8, animation_name: ?[]const u8) ![]u8 {
    const animations_json = if (animation_name) |name|
        try std.fmt.allocPrint(
            allocator,
            "[{{\"name\":\"{s}\",\"samplers\":[{{\"input\":7,\"output\":8,\"interpolation\":\"LINEAR\"}}],\"channels\":[{{\"sampler\":0,\"target\":{{\"node\":2,\"path\":\"translation\"}}}}]}}]",
            .{name},
        )
    else
        try allocator.dupe(u8, "[]");
    defer allocator.free(animations_json);

    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);

    // 0: POSITION (3 * vec3 f32 = 36 bytes)
    const pos_off = bin.items.len;
    for ([_]f32{ 0, 1, 0, -1, -1, 0, 1, -1, 0 }) |f| try appendF32(&bin, allocator, f);

    // 1: NORMAL (3 * vec3 f32 = 36 bytes)
    const norm_off = bin.items.len;
    for ([_]f32{ 0, 0, 1, 0, 0, 1, 0, 0, 1 }) |f| try appendF32(&bin, allocator, f);

    // 2: TEXCOORD_0 (3 * vec2 f32 = 24 bytes)
    const uv_off = bin.items.len;
    for ([_]f32{ 0.5, 0.0, 0.0, 1.0, 1.0, 1.0 }) |f| try appendF32(&bin, allocator, f);

    // 3: JOINTS_0 (3 * vec4 u8 = 12 bytes)
    const joints_off = bin.items.len;
    try bin.appendSlice(allocator, &.{ 0, 1, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0 });

    // 4: WEIGHTS_0 (3 * vec4 f32 = 48 bytes)
    const weights_off = bin.items.len;
    for ([_]f32{ 0.75, 0.25, 0, 0, 0.5, 0.5, 0, 0, 1.0, 0, 0, 0 }) |f| try appendF32(&bin, allocator, f);

    // 5: indices (3 * u16 = 6 bytes + 2 bytes pad)
    const idx_off = bin.items.len;
    try appendU16(&bin, allocator, 0);
    try appendU16(&bin, allocator, 1);
    try appendU16(&bin, allocator, 2);
    try bin.appendSlice(allocator, &.{ 0, 0 });

    // 6: inverseBindMatrices (2 * mat4 f32 = 128 bytes)
    const ibm_off = bin.items.len;
    const id_mat = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    for (id_mat) |f| try appendF32(&bin, allocator, f);
    for (id_mat) |f| try appendF32(&bin, allocator, f);

    // 7: animation input times (2 * f32 = 8 bytes)
    const time_off = bin.items.len;
    try appendF32(&bin, allocator, 0.0);
    try appendF32(&bin, allocator, 1.0);

    // 8: animation output translations (2 * vec3 f32 = 24 bytes)
    const anim_val_off = bin.items.len;
    for ([_]f32{ 0, 0, 0, 0, 2, 0 }) |f| try appendF32(&bin, allocator, f);

    // 9: embedded image bytes (4 bytes)
    const img_off = bin.items.len;
    try bin.appendSlice(allocator, &.{ image_first_byte, 'P', 'N', 'G' });

    while (bin.items.len % 4 != 0) try bin.append(allocator, 0);

    const json = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "scene": 0,
        \\  "scenes": [{{ "name": "MainScene", "nodes": [0, 1] }}],
        \\  "nodes": [
        \\    {{ "name": "Root", "mesh": 0, "skin": 0, "children": [2] }},
        \\    {{ "name": "Weapon", "mesh": 1, "translation": [2.0, 0.0, 0.0] }},
        \\    {{ "name": "Bone0", "children": [3] }},
        \\    {{ "name": "Bone1" }}
        \\  ],
        \\  "buffers": [{{ "byteLength": {d} }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 24 }},
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 12 }},
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 48 }},
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 6 }},
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 128 }},
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 8 }},
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 24 }},
        \\    {{ "buffer": 0, "byteOffset": {d}, "byteLength": 4 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC2" }},
        \\    {{ "bufferView": 3, "componentType": 5121, "count": 3, "type": "VEC4" }},
        \\    {{ "bufferView": 4, "componentType": 5126, "count": 3, "type": "VEC4" }},
        \\    {{ "bufferView": 5, "componentType": 5123, "count": 3, "type": "SCALAR" }},
        \\    {{ "bufferView": 6, "componentType": 5126, "count": 2, "type": "MAT4" }},
        \\    {{ "bufferView": 7, "componentType": 5126, "count": 2, "type": "SCALAR" }},
        \\    {{ "bufferView": 8, "componentType": 5126, "count": 2, "type": "VEC3" }}
        \\  ],
        \\  "materials": [{{
        \\    "name": "ArmorMat",
        \\    "pbrMetallicRoughness": {{
        \\      "baseColorFactor": [0.8, 0.2, 0.1, 1.0],
        \\      "metallicFactor": 0.9,
        \\      "roughnessFactor": 0.25,
        \\      "baseColorTexture": {{ "index": 0 }}
        \\    }},
        \\    "alphaMode": "MASK",
        \\    "alphaCutoff": 0.4,
        \\    "doubleSided": true
        \\  }}],
        \\  "images": [{{ "name": "Albedo", "bufferView": 9, "mimeType": "image/png" }}],
        \\  "textures": [{{ "name": "AlbedoTex", "source": 0 }}],
        \\  "meshes": [
        \\    {{ "name": "Body", "primitives": [{{
        \\      "attributes": {{ "POSITION": 0, "NORMAL": 1, "TEXCOORD_0": 2, "JOINTS_0": 3, "WEIGHTS_0": 4 }},
        \\      "indices": 5,
        \\      "material": 0,
        \\      "targets": [{{ "POSITION": 0 }}]
        \\    }}] }},
        \\    {{ "name": "Sword", "primitives": [{{
        \\      "attributes": {{ "POSITION": 0 }},
        \\      "indices": 5,
        \\      "material": 0
        \\    }}] }}
        \\  ],
        \\  "skins": [{{ "name": "Armature", "skeleton": 2, "joints": [2, 3], "inverseBindMatrices": 6 }}],
        \\  "animations": {s}
        \\}}
    , .{ bin.items.len, pos_off, norm_off, uv_off, joints_off, weights_off, idx_off, ibm_off, time_off, anim_val_off, img_off, animations_json });
    defer allocator.free(json);

    const json_pad = (4 - (json.len % 4)) % 4;
    const json_chunk_len: u32 = @intCast(json.len + json_pad);
    const bin_chunk_len: u32 = @intCast(bin.items.len);
    const total_len: u32 = 12 + 8 + json_chunk_len + 8 + bin_chunk_len;

    var glb: std.ArrayList(u8) = .empty;
    errdefer glb.deinit(allocator);

    try appendU32(&glb, allocator, render_3d.gltf.GLB_MAGIC);
    try appendU32(&glb, allocator, 2);
    try appendU32(&glb, allocator, total_len);

    try appendU32(&glb, allocator, json_chunk_len);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_CHUNK_JSON);
    try glb.appendSlice(allocator, json);
    for (0..json_pad) |_| try glb.append(allocator, ' ');

    try appendU32(&glb, allocator, bin_chunk_len);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_CHUNK_BIN);
    try glb.appendSlice(allocator, bin.items);

    return try glb.toOwnedSlice(allocator);
}

test "loadGltfSceneFromMemory parses multi-mesh GLB with materials, textures, skins, animations, morph targets, and hierarchy" {
    const glb_bytes = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_bytes);

    var sc = try render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, glb_bytes, null);
    defer sc.deinit();

    try testing.expectEqual(@as(usize, 2), sc.meshes.len);
    try testing.expectEqualStrings("Body", sc.meshes[0].name.?);
    try testing.expectEqual(@as(usize, 1), sc.meshes[0].primitives[0].morph_target_count);
    try testing.expect(sc.meshes[0].primitives[0].joint_indices != null);
    try testing.expect(sc.meshes[0].primitives[0].joint_weights != null);
    try testing.expectApproxEqAbs(@as(f32, 0.75), sc.meshes[0].primitives[0].joint_weights.?[0][0], 1e-6);

    try testing.expectEqual(@as(usize, 1), sc.materials.len);
    try testing.expectEqualStrings("ArmorMat", sc.materials[0].name.?);
    try testing.expectApproxEqAbs(@as(f32, 0.9), sc.materials[0].metallic_factor, 1e-6);
    try testing.expectEqual(pbr.AlphaMode.mask, sc.materials[0].alpha_mode);
    try testing.expect(sc.materials[0].double_sided);
    try testing.expectEqual(@as(?usize, 0), sc.materials[0].base_color_tex);

    try testing.expectEqual(@as(usize, 1), sc.images.len);
    try testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G' }, sc.images[0].data.?);
    try testing.expectEqual(@as(usize, 1), sc.textures.len);
    try testing.expectEqual(@as(?usize, 0), sc.textures[0].source);

    try testing.expectEqual(@as(usize, 1), sc.skins.len);
    try testing.expectEqual(@as(?usize, 2), sc.skins[0].skeleton_root);
    try testing.expectEqual(@as(usize, 2), sc.skins[0].joints.len);
    try testing.expectEqual(@as(usize, 2), sc.skins[0].inverse_bind_matrices.len);
    try testing.expectApproxEqAbs(@as(f32, 1.0), sc.skins[0].inverse_bind_matrices[0][0], 1e-6);

    try testing.expectEqual(@as(usize, 1), sc.animations.len);
    try testing.expectEqualStrings("Idle", sc.animations[0].name.?);
    try testing.expectEqual(@as(usize, 1), sc.animations[0].samplers.len);
    try testing.expectEqual(@as(usize, 2), sc.animations[0].samplers[0].input_times.len);
    try testing.expectEqual(@as(usize, 6), sc.animations[0].samplers[0].output_values.len);
    try testing.expectEqual(render_3d.gltf.GltfAnimationPath.translation, sc.animations[0].channels[0].path);

    try testing.expectEqual(@as(usize, 4), sc.nodes.len);
    try testing.expectEqual(@as(usize, 1), sc.scenes.len);
    try testing.expectEqual(@as(?usize, 0), sc.default_scene);
}

test "AssetService loads GLB via gltf_asset_loader and publishes typed sub-assets and external dependencies" {
    const glb_bytes = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_bytes);

    // Also test .gltf with external .bin dependency
    var raw_bin: [42]u8 = @splat(0);
    for ([_]f32{ 0, 1, 0, -1, -1, 0, 1, -1, 0 }, 0..) |f, i| {
        std.mem.writeInt(u32, raw_bin[i * 4 ..][0..4], @bitCast(f), .little);
    }
    std.mem.writeInt(u16, raw_bin[36..38], 0, .little);
    std.mem.writeInt(u16, raw_bin[38..40], 1, .little);
    std.mem.writeInt(u16, raw_bin[40..42], 2, .little);

    const ext_gltf =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "buffers": [{ "uri": "ext_mesh.bin", "byteLength": 42 }],
        \\  "bufferViews": [
        \\    { "buffer": 0, "byteOffset": 0, "byteLength": 36 },
        \\    { "buffer": 0, "byteOffset": 36, "byteLength": 6 }
        \\  ],
        \\  "accessors": [
        \\    { "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" },
        \\    { "bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR" }
        \\  ],
        \\  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 }, "indices": 1 }] }]
        \\}
    ;

    const BinImporter = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "bin/raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/character.glb", glb_bytes);
    try mem_src.put("models/ext_mesh.bin", &raw_bin);
    try mem_src.put("models/ext.gltf", ext_gltf);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try svc.registerImporter(.{ .id = "bin", .extension = ".bin", .import_fn = BinImporter.importFn });
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    const char_handle = try svc.load(render_3d.gltf.GltfScene, "memory://models/character.glb");
    const char_scene = char_handle.get(&svc).?;
    try testing.expectEqual(@as(usize, 2), char_scene.meshes.len);

    const mesh0 = svc.getSubAssetTyped(render_3d.gltf.MeshData, char_handle.raw, "Mesh0/Primitive0").?;
    try testing.expectEqual(@as(usize, 3), mesh0.get(&svc).?.vertices.len);
    const mesh1 = svc.getSubAssetTyped(render_3d.gltf.MeshData, char_handle.raw, "Mesh1/Primitive0").?;
    try testing.expectEqual(@as(usize, 3), mesh1.get(&svc).?.indices.len);

    const mat0 = svc.getSubAssetTyped(render_3d.gltf.GltfMaterial, char_handle.raw, "Material0").?;
    try testing.expectEqualStrings("ArmorMat", mat0.get(&svc).?.name.?);
    const tex0 = svc.getSubAssetTyped(render_3d.gltf.GltfTexture, char_handle.raw, "Texture0").?;
    try testing.expectEqual(@as(?usize, 0), tex0.get(&svc).?.source);
    const skel0 = svc.getSubAssetTyped(render_3d.gltf.GltfSkin, char_handle.raw, "Skeleton0").?;
    try testing.expectEqual(@as(usize, 2), skel0.get(&svc).?.joints.len);
    const anim0 = svc.getSubAssetTyped(render_3d.gltf.GltfAnimation, char_handle.raw, "Animation0").?;
    try testing.expectEqualStrings("Idle", anim0.get(&svc).?.name.?);
    const scene0 = svc.getSubAssetTyped(render_3d.gltf.GltfSceneRoot, char_handle.raw, "Scene0").?;
    try testing.expectEqual(@as(usize, 2), scene0.get(&svc).?.nodes.len);

    // External .bin dependency resolution
    const ext_handle = try svc.load(render_3d.gltf.GltfScene, "memory://models/ext.gltf");
    try testing.expectEqual(@as(usize, 1), svc.dependenciesOf(ext_handle.raw).len);
    try testing.expect(svc.isLoadedWithDependencies(ext_handle.raw));
}

test "GltfRuntimeBridge registers materials, tracks CPU vs GPU residency, and reacts to AssetEvent hot reload and unload" {
    const glb_bytes = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_bytes);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/character.glb", glb_bytes);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();

    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();

    const char_handle = try svc.load(render_3d.gltf.GltfScene, "memory://models/character.glb");
    const mat_sub = svc.getSubAsset(char_handle.raw, "Material0").?;
    const mesh_sub = svc.getSubAsset(char_handle.raw, "Mesh0/Primitive0").?;

    // Drain initial .added events
    _ = try bridge.pollEvents(&svc, &mat_reg);

    // Register material & mesh
    const pbr_mat_h = try bridge.registerMaterial(&svc, &mat_reg, mat_sub);
    const mesh_id = try bridge.registerMesh(&svc, mesh_sub);
    try testing.expectEqual(pbr_mat_h, bridge.getMaterialHandle(mat_sub).?);
    try testing.expectEqual(mat_sub, bridge.getAssetForMaterial(pbr_mat_h).?);
    try testing.expectEqual(mesh_id, bridge.getMeshId(mesh_sub).?);
    try testing.expectEqual(mesh_sub, bridge.getAssetForMesh(mesh_id).?);
    try testing.expectApproxEqAbs(@as(f32, 0.9), mat_reg.getConst(pbr_mat_h).?.metallic, 1e-6);

    // Distinguish CPU vs GPU residency
    try testing.expect(!bridge.isGpuReady(&svc, mat_sub));
    try testing.expect(bridge.markGpuReady(&svc, mat_sub));
    try testing.expect(bridge.isGpuReady(&svc, mat_sub));
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(mat_sub).?);

    // React to .modified / .invalidated events -> drops GPU residency back to .cpu_only
    const mod_events = [_]assets.AssetEvent{
        .{ .kind = .modified, .handle = mat_sub, .uri = "memory://models/character.glb#Material0", .version = 2 },
    };
    bridge.processEvents(&svc, &mat_reg, &mod_events);
    try testing.expect(!bridge.isGpuReady(&svc, mat_sub));
    try testing.expectEqual(assets.GpuResidencyState.cpu_only, svc.getGpuState(mat_sub).?);
    try testing.expectEqual(@as(usize, 1), bridge.reloaded_count);

    // React to .removed event on unload -> removes material from MaterialRegistry and bridge
    try testing.expect(try svc.unload(mat_sub));
    _ = try bridge.pollEvents(&svc, &mat_reg);
    try testing.expect(mat_reg.getConst(pbr_mat_h) == null);
    try testing.expect(bridge.getMaterialHandle(mat_sub) == null);
    try testing.expectEqual(@as(usize, 1), bridge.removed_count);
}

test "P0-04: malformed glTF JSON type mismatches, overflow offsets/strides, accessor type mismatches, and OOB indices return errors without panicking" {
    // 1. componentType as string
    const bad_comp_type =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "buffers": [{ "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAA", "byteLength": 12 }],
        \\  "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 12 }],
        \\  "accessors": [{ "bufferView": 0, "componentType": "5126", "count": 1, "type": "VEC3" }],
        \\  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }]
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, bad_comp_type, null));
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfFromMemory(testing.allocator, bad_comp_type, null));

    // 2. nodes as integer instead of array
    const bad_nodes =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "nodes": 42
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, bad_nodes, null));

    // 3. Overflow byteOffset + byteLength
    const overflow_off =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "buffers": [{ "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAA", "byteLength": 12 }],
        \\  "bufferViews": [{ "buffer": 0, "byteOffset": 9223372036854775800, "byteLength": 12 }],
        \\  "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 1, "type": "VEC3" }],
        \\  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }]
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, overflow_off, null));

    // 4. byteStride < elem_size (stride 4 for VEC3 f32 = 12 bytes)
    const bad_stride =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "buffers": [{ "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "byteLength": 24 }],
        \\  "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 24, "byteStride": 4 }],
        \\  "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 2, "type": "VEC3" }],
        \\  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }]
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, bad_stride, null));

    // 5. Mismatched accessor types: SCALAR passed as JOINTS_0 (expects VEC4) and SCALAR as inverseBindMatrices (expects MAT4)
    const bad_joints_type =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "buffers": [{ "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAA", "byteLength": 12 }],
        \\  "bufferViews": [
        \\    { "buffer": 0, "byteOffset": 0, "byteLength": 12 },
        \\    { "buffer": 0, "byteOffset": 0, "byteLength": 1 }
        \\  ],
        \\  "accessors": [
        \\    { "bufferView": 0, "componentType": 5126, "count": 1, "type": "VEC3" },
        \\    { "bufferView": 1, "componentType": 5121, "count": 1, "type": "SCALAR" }
        \\  ],
        \\  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0, "JOINTS_0": 1 } }] }]
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, bad_joints_type, null));

    const bad_ibm_type =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "buffers": [{ "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAA", "byteLength": 12 }],
        \\  "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 4 }],
        \\  "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 1, "type": "SCALAR" }],
        \\  "skins": [{ "joints": [0], "inverseBindMatrices": 0 }]
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, bad_ibm_type, null));

    // 6. Out-of-bounds vertex index (index 5 >= vertex_count 1)
    var oob_bin: [16]u8 = @splat(0);
    std.mem.writeInt(u16, oob_bin[12..14], 5, .little);
    var b64_buf: [32]u8 = undefined;
    const b64 = std.base64.standard.Encoder.encode(&b64_buf, &oob_bin);
    const oob_idx_json = try std.fmt.allocPrint(testing.allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "buffers": [{{ "uri": "data:application/octet-stream;base64,{s}", "byteLength": 16 }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": 0, "byteLength": 12 }},
        \\    {{ "buffer": 0, "byteOffset": 12, "byteLength": 2 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 1, "type": "VEC3" }},
        \\    {{ "bufferView": 1, "componentType": 5123, "count": 1, "type": "SCALAR" }}
        \\  ],
        \\  "meshes": [{{ "primitives": [{{ "attributes": {{ "POSITION": 0 }}, "indices": 1 }}] }}]
        \\}}
    , .{b64});
    defer testing.allocator.free(oob_idx_json);
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, oob_idx_json, null));
}

test "P0-04: deterministic fuzzing of loadGltfSceneFromMemory across mutated and truncated GLBs has zero panics and zero leaks" {
    const base_glb = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(base_glb);

    // Truncation sweep
    for (0..@min(base_glb.len, 96)) |cut| {
        if (render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, base_glb[0..cut], null)) |sc_val| {
            var sc = sc_val;
            sc.deinit();
        } else |_| {}
    }

    // Deterministic PRNG byte mutation sweep
    var prng = std.Random.DefaultPrng.init(0x5EED_CAFE_1234_5678);
    const rand = prng.random();
    const work = try testing.allocator.dupe(u8, base_glb);
    defer testing.allocator.free(work);

    for (0..64) |_| {
        @memcpy(work, base_glb);
        const mutations = 1 + (rand.uintLessThan(usize, 6));
        for (0..mutations) |_| {
            const pos = rand.uintLessThan(usize, work.len);
            work[pos] = rand.int(u8);
        }
        if (render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, work, null)) |sc_val| {
            var sc = sc_val;
            sc.deinit();
        } else |_| {}
    }
}

test "P1-11: GltfRuntimeBridge remaps texture index 0 in two different GLBs to distinct GPU texture IDs and supports uploadScene/releaseScene" {
    const glb_a = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_a);
    const glb_b = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_b);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/a.glb", glb_a);
    try mem_src.put("models/b.glb", glb_b);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();

    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();

    const scene_a = try svc.load(render_3d.gltf.GltfScene, "memory://models/a.glb");
    const scene_b = try svc.load(render_3d.gltf.GltfScene, "memory://models/b.glb");

    try bridge.uploadScene(&svc, &mat_reg, scene_a.raw);
    try bridge.uploadScene(&svc, &mat_reg, scene_b.raw);

    const mat_a_sub = svc.getSubAsset(scene_a.raw, "Material0").?;
    const mat_b_sub = svc.getSubAsset(scene_b.raw, "Material0").?;
    const tex_a_sub = svc.getSubAsset(scene_a.raw, "Texture0").?;
    const tex_b_sub = svc.getSubAsset(scene_b.raw, "Texture0").?;

    const mat_a_h = bridge.getMaterialHandle(mat_a_sub).?;
    const mat_b_h = bridge.getMaterialHandle(mat_b_sub).?;
    const std_a = mat_reg.getConst(mat_a_h).?;
    const std_b = mat_reg.getConst(mat_b_h).?;

    try testing.expect(std_a.base_color_tex != 0);
    try testing.expect(std_b.base_color_tex != 0);
    try testing.expect(std_a.base_color_tex != std_b.base_color_tex);
    try testing.expectEqual(std_a.base_color_tex, bridge.getTextureId(tex_a_sub).?);
    try testing.expectEqual(std_b.base_color_tex, bridge.getTextureId(tex_b_sub).?);
    try testing.expect(!bridge.isGpuReady(&svc, scene_a.raw));
    try testing.expect(!bridge.isGpuReady(&svc, tex_a_sub));
    try testing.expectEqual(assets.GpuResidencyState.cpu_only, svc.getGpuState(scene_a.raw).?);

    // releaseScene cleans up runtime resources and keeps state .cpu_only
    bridge.releaseScene(&svc, &mat_reg, scene_a.raw);
    try testing.expect(!bridge.isGpuReady(&svc, scene_a.raw));
    try testing.expect(!bridge.isGpuReady(&svc, tex_a_sub));
    try testing.expect(bridge.getMaterialHandle(mat_a_sub) == null);
    try testing.expect(bridge.getTextureId(tex_a_sub) == null);
    try testing.expect(mat_reg.getConst(mat_a_h) == null);
    // Model B remains untouched
    try testing.expect(mat_reg.getConst(mat_b_h) != null);
}

fn buildTwoMeshOrOneMeshGlb(allocator: std.mem.Allocator, include_second_mesh: bool) ![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    for ([_]f32{ 0, 1, 0, -1, -1, 0, 1, -1, 0 }) |f| try appendF32(&bin, allocator, f);
    try appendU16(&bin, allocator, 0);
    try appendU16(&bin, allocator, 1);
    try appendU16(&bin, allocator, 2);
    try bin.appendSlice(allocator, &.{ 0, 0 });

    const meshes_json = if (include_second_mesh)
        \\  "meshes": [
        \\    { "name": "M0", "primitives": [{ "attributes": { "POSITION": 0 }, "indices": 1 }] },
        \\    { "name": "M1", "primitives": [{ "attributes": { "POSITION": 0 }, "indices": 1 }] }
        \\  ]
    else
        \\  "meshes": [
        \\    { "name": "M0", "primitives": [{ "attributes": { "POSITION": 0 }, "indices": 1 }] }
        \\  ]
    ;

    const json = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "buffers": [{{ "byteLength": {d} }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 36, "byteLength": 6 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR" }}
        \\  ],
        \\{s}
        \\}}
    , .{ bin.items.len, meshes_json });
    defer allocator.free(json);

    const json_pad = (4 - (json.len % 4)) % 4;
    const json_chunk_len: u32 = @intCast(json.len + json_pad);
    const bin_chunk_len: u32 = @intCast(bin.items.len);
    const total_len: u32 = 12 + 8 + json_chunk_len + 8 + bin_chunk_len;

    var glb: std.ArrayList(u8) = .empty;
    errdefer glb.deinit(allocator);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_MAGIC);
    try appendU32(&glb, allocator, 2);
    try appendU32(&glb, allocator, total_len);
    try appendU32(&glb, allocator, json_chunk_len);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_CHUNK_JSON);
    try glb.appendSlice(allocator, json);
    for (0..json_pad) |_| try glb.append(allocator, ' ');
    try appendU32(&glb, allocator, bin_chunk_len);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_CHUNK_BIN);
    try glb.appendSlice(allocator, bin.items);
    return try glb.toOwnedSlice(allocator);
}

test "Real GLB hot-reload preserves #Mesh0/Primitive0 handle, adds #Mesh1/Primitive0, retires removed sub-assets, and updates GltfRuntimeBridge" {
    const glb_v1 = try buildTwoMeshOrOneMeshGlb(testing.allocator, false);
    defer testing.allocator.free(glb_v1);
    const glb_v2 = try buildTwoMeshOrOneMeshGlb(testing.allocator, true);
    defer testing.allocator.free(glb_v2);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/dynamic.glb", glb_v1);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();

    const scene_h = try svc.load(render_3d.gltf.GltfScene, "memory://models/dynamic.glb");
    try bridge.uploadScene(&svc, &mat_reg, scene_h.raw);
    _ = try bridge.pollEvents(&svc, &mat_reg);

    const mesh0_before = svc.getSubAsset(scene_h.raw, "Mesh0/Primitive0").?;
    const mesh0_id_before = bridge.getMeshId(mesh0_before).?;
    try testing.expect(svc.getSubAsset(scene_h.raw, "Mesh1/Primitive0") == null);

    // Reload v1 -> v2 (adds Mesh1/Primitive0)
    try mem_src.put("models/dynamic.glb", glb_v2);
    _ = try svc.pollHotReload();
    _ = try bridge.pollEvents(&svc, &mat_reg);

    const mesh0_after = svc.getSubAsset(scene_h.raw, "Mesh0/Primitive0").?;
    try testing.expectEqual(mesh0_before, mesh0_after);
    try testing.expectEqual(mesh0_id_before, bridge.getMeshId(mesh0_after).?);
    try testing.expect(!bridge.isGpuReady(&svc, mesh0_after));

    const mesh1_added = svc.getSubAsset(scene_h.raw, "Mesh1/Primitive0").?;
    try testing.expect(bridge.getMeshId(mesh1_added) != null);

    // Reload v2 -> v1 (retires Mesh1/Primitive0)
    try mem_src.put("models/dynamic.glb", glb_v1);
    try svc.reloadUri("memory://models/dynamic.glb");
    _ = try bridge.pollEvents(&svc, &mat_reg);

    try testing.expect(svc.getSubAsset(scene_h.raw, "Mesh1/Primitive0") == null);
    try testing.expect(bridge.getMeshId(mesh1_added) == null);
    try testing.expect(bridge.removed_count >= 1);
}

test "Real GLB hot-reload updates and removes animation labels while invalidating cached runtime clips" {
    const glb_idle = try buildTestCharacterGlbVariant(testing.allocator, 0x89, "Idle");
    defer testing.allocator.free(glb_idle);
    const glb_walk = try buildTestCharacterGlbVariant(testing.allocator, 0x89, "Walk");
    defer testing.allocator.free(glb_walk);
    const glb_no_animation = try buildTestCharacterGlbVariant(testing.allocator, 0x89, null);
    defer testing.allocator.free(glb_no_animation);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/animated.glb", glb_idle);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    var anim_svc = render_3d.animation.AnimationService.init(testing.allocator);
    defer anim_svc.deinit();
    var world = engine.World.init(testing.allocator, @bitCast(@as(u64, 1)));
    defer world.deinit();

    const scene_h = try svc.load(render_3d.gltf.GltfScene, "memory://models/animated.glb");
    const scene_root_before = svc.getSubAsset(scene_h.raw, "Scene0").?;
    const animation_before = svc.getSubAssetTyped(render_3d.gltf.GltfAnimation, scene_h.raw, "Animation0").?;
    try testing.expectEqualStrings("Idle", animation_before.get(&svc).?.name.?);

    var idle_instance = try render_3d.spawnGltfScene(testing.allocator, &world, &svc, &bridge, scene_h.raw, .{
        .animations = true,
        .animation_service = &anim_svc,
    });
    const idle_clip = idle_instance.clips[0];
    try testing.expectEqualStrings("Idle", anim_svc.getClip(idle_clip).?.name.?);
    try testing.expectEqual(@as(u32, 2), anim_svc.clips.get(idle_clip).?.ref_count);

    try mem_src.put("models/animated.glb", glb_walk);
    _ = try svc.pollHotReload();
    _ = try bridge.pollEvents(&svc, &mat_reg);
    try testing.expectEqual(@as(usize, 0), bridge.scene_clips.count());
    try testing.expectEqual(@as(u32, 1), anim_svc.clips.get(idle_clip).?.ref_count);
    try testing.expectEqual(scene_root_before, svc.getSubAsset(scene_h.raw, "Scene0").?);
    const animation_after = svc.getSubAssetTyped(render_3d.gltf.GltfAnimation, scene_h.raw, "Animation0").?;
    try testing.expectEqual(animation_before, animation_after);
    try testing.expectEqualStrings("Walk", animation_after.get(&svc).?.name.?);

    var walk_instance = try render_3d.spawnGltfScene(testing.allocator, &world, &svc, &bridge, scene_h.raw, .{
        .animations = true,
        .animation_service = &anim_svc,
    });
    const walk_clip = walk_instance.clips[0];
    try testing.expect(walk_clip != idle_clip);
    try testing.expectEqualStrings("Walk", anim_svc.getClip(walk_clip).?.name.?);
    try testing.expectEqual(@as(usize, 1), bridge.scene_clips.count());

    try mem_src.put("models/animated.glb", glb_no_animation);
    _ = try svc.pollHotReload();
    _ = try bridge.pollEvents(&svc, &mat_reg);
    try testing.expectEqual(@as(usize, 0), bridge.scene_clips.count());
    try testing.expect(svc.getSubAsset(scene_h.raw, "Animation0") == null);
    try testing.expectEqual(scene_root_before, svc.getSubAsset(scene_h.raw, "Scene0").?);
    try testing.expectEqual(@as(u32, 1), anim_svc.clips.get(walk_clip).?.ref_count);

    walk_instance.deinit(&world, &svc);
    try testing.expect(anim_svc.getClip(walk_clip) == null);
    idle_instance.deinit(&world, &svc);
    try testing.expect(anim_svc.getClip(idle_clip) == null);
}

test "GltfRuntimeBridge texture hot reload swaps GPU payload in place and preserves the previous texture on upload failure" {
    const MockGpu = struct {
        next_texture: u64 = 500,
        upload_calls: usize = 0,
        fail_on_call: ?usize = null,
        fail_all: bool = false,
        destroyed: std.ArrayList(u64) = .empty,
        uploaded_image_markers: std.ArrayList(u8) = .empty,

        fn uploadTexture(
            ctx: *anyopaque,
            _: *const render_3d.gltf.GltfTexture,
            image: ?*const render_3d.gltf.GltfImage,
            _: render_3d.ColorSpace,
        ) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const call = self.upload_calls;
            self.upload_calls += 1;
            if (self.fail_all or self.fail_on_call == call) return error.OutOfDeviceMemory;
            const source = image orelse return error.MissingImage;
            const data = source.data orelse return error.MissingImage;
            if (data.len == 0) return error.MissingImage;
            try self.uploaded_image_markers.append(testing.allocator, data[0]);
            const handle = self.next_texture;
            self.next_texture += 1;
            return handle;
        }

        fn destroyTexture(ctx: *anyopaque, handle: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed.append(testing.allocator, handle) catch unreachable;
        }

        fn hooks(self: *@This()) render_3d.GpuResourceHooks {
            return .{
                .context = self,
                .upload_mesh = struct {
                    fn call(_: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
                        return 1;
                    }
                }.call,
                .destroy_mesh = struct {
                    fn call(_: *anyopaque, _: u64) void {}
                }.call,
                .upload_texture = uploadTexture,
                .destroy_texture = destroyTexture,
            };
        }
    };

    const glb_v1 = try buildTestCharacterGlbWithImageByte(testing.allocator, 0x89);
    defer testing.allocator.free(glb_v1);
    const glb_v2 = try buildTestCharacterGlbWithImageByte(testing.allocator, 0x8a);
    defer testing.allocator.free(glb_v2);
    const glb_v3 = try buildTestCharacterGlbWithImageByte(testing.allocator, 0x8b);
    defer testing.allocator.free(glb_v3);
    const glb_v4 = try buildTestCharacterGlbWithImageByte(testing.allocator, 0x8c);
    defer testing.allocator.free(glb_v4);

    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    try source.put("models/texture-swap.glb", glb_v1);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(source.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();
    var gpu = MockGpu{};
    defer gpu.destroyed.deinit(testing.allocator);
    defer gpu.uploaded_image_markers.deinit(testing.allocator);
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(gpu.hooks());

    const scene_handle = try svc.load(render_3d.gltf.GltfScene, "memory://models/texture-swap.glb");
    const texture_asset = svc.getSubAsset(scene_handle.raw, "Texture0").?;
    try bridge.uploadScene(&svc, &mat_reg, scene_handle.raw);
    const logical_texture = bridge.getTextureId(texture_asset).?;
    const first_gpu_texture = bridge.getGpuTextureHandle(logical_texture).?;
    try testing.expectEqual(@as(u64, 500), first_gpu_texture);
    try testing.expectEqual(@as(u8, 0x89), gpu.uploaded_image_markers.items[0]);

    try source.put("models/texture-swap.glb", glb_v2);
    try svc.reloadUri("memory://models/texture-swap.glb");
    _ = try bridge.pollEvents(&svc, &mat_reg);
    try testing.expectEqual(logical_texture, bridge.getTextureId(texture_asset).?);
    const second_gpu_texture = bridge.getGpuTextureHandle(logical_texture).?;
    try testing.expectEqual(@as(u64, 501), second_gpu_texture);
    try testing.expectEqualSlices(u64, &.{first_gpu_texture}, gpu.destroyed.items);
    try testing.expectEqual(@as(u8, 0x8a), gpu.uploaded_image_markers.items[1]);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(texture_asset).?);

    // A failed replacement must keep the currently bound GPU texture alive and mapped.
    gpu.fail_all = true;
    try source.put("models/texture-swap.glb", glb_v3);
    try svc.reloadUri("memory://models/texture-swap.glb");
    _ = try bridge.pollEvents(&svc, &mat_reg);
    try testing.expectEqual(logical_texture, bridge.getTextureId(texture_asset).?);
    try testing.expectEqual(second_gpu_texture, bridge.getGpuTextureHandle(logical_texture).?);
    try testing.expectEqualSlices(u64, &.{first_gpu_texture}, gpu.destroyed.items);
    try testing.expectEqual(assets.GpuResidencyState.gpu_failed, svc.getGpuState(texture_asset).?);

    // A later valid reload retries against the same logical ID, then retires the old GPU handle.
    gpu.fail_all = false;
    try source.put("models/texture-swap.glb", glb_v4);
    try svc.reloadUri("memory://models/texture-swap.glb");
    _ = try bridge.pollEvents(&svc, &mat_reg);
    try testing.expectEqual(logical_texture, bridge.getTextureId(texture_asset).?);
    try testing.expectEqual(@as(u64, 502), bridge.getGpuTextureHandle(logical_texture).?);
    try testing.expectEqualSlices(u64, &.{ first_gpu_texture, second_gpu_texture }, gpu.destroyed.items);
    try testing.expectEqual(@as(u8, 0x8c), gpu.uploaded_image_markers.items[2]);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(texture_asset).?);
}

test "external glTF image replacement revalidates materials and parent reload removes texture assets" {
    const MockGpu = struct {
        next_handle: u64 = 800,
        uploaded_markers: std.ArrayList(u8) = .empty,
        destroyed: std.ArrayList(u64) = .empty,

        fn uploadTexture(
            ctx: *anyopaque,
            _: *const render_3d.gltf.GltfTexture,
            image: ?*const render_3d.gltf.GltfImage,
            _: render_3d.ColorSpace,
        ) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const data = (image orelse return error.MissingImage).data orelse return error.MissingImage;
            if (data.len == 0) return error.MissingImage;
            try self.uploaded_markers.append(testing.allocator, data[0]);
            const result = self.next_handle;
            self.next_handle += 1;
            return result;
        }

        fn destroyTexture(ctx: *anyopaque, handle: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed.append(testing.allocator, handle) catch unreachable;
        }

        fn hooks(self: *@This()) render_3d.GpuResourceHooks {
            return .{
                .context = self,
                .upload_mesh = struct {
                    fn upload(_: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
                        return 1;
                    }
                }.upload,
                .destroy_mesh = struct {
                    fn destroy(_: *anyopaque, _: u64) void {}
                }.destroy,
                .upload_texture = uploadTexture,
                .destroy_texture = destroyTexture,
            };
        }
    };

    const ImageImporter = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, source: []const u8) !assets.AssetArtifact {
            return .{
                .kind = try allocator.dupe(u8, "image/png"),
                .bytes = try allocator.dupe(u8, source),
            };
        }
    };

    const scene_v1 =
        \\{"asset":{"version":"2.0"},"images":[{"uri":"albedo.png"}],"textures":[{"source":0}],"materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicFactor":0.2}}]}
    ;
    const scene_v2 =
        \\{"asset":{"version":"2.0"},"images":[{"uri":"albedo.png"}],"textures":[{"source":0}],"materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0},"metallicFactor":0.8}}]}
    ;
    const scene_without_assets =
        \\{"asset":{"version":"2.0"}}
    ;

    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    try source.put("models/albedo.png", &.{ 0x11, 0x22 });
    try source.put("models/external.gltf", scene_v1);

    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerSource(source.descriptor("mem", "memory", 100, 0));
    try service.registerImporter(.{ .id = "image", .extension = ".png", .import_fn = ImageImporter.importFn });
    try render_3d.registerGltfLoaders(&service, render_3d.MODULE_OWNER_ID);

    var materials = try pbr.MaterialRegistry.init(testing.allocator);
    defer materials.deinit();
    var gpu = MockGpu{};
    defer gpu.uploaded_markers.deinit(testing.allocator);
    defer gpu.destroyed.deinit(testing.allocator);
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(gpu.hooks());

    const scene_handle = try service.load(render_3d.gltf.GltfScene, "memory://models/external.gltf");
    const image_handle = try service.loadUri("memory://models/albedo.png");
    const texture_asset = service.getSubAsset(scene_handle.raw, "Texture0").?;
    const material_asset = service.getSubAsset(scene_handle.raw, "Material0").?;
    try testing.expectEqual(@as(usize, 1), service.dependenciesOf(scene_handle.raw).len);
    try bridge.uploadScene(&service, &materials, scene_handle.raw);
    _ = try bridge.pollEvents(&service, &materials);

    const texture_id = bridge.getTextureId(texture_asset).?;
    const first_gpu_texture = bridge.getGpuTextureHandle(texture_id).?;
    const material_handle = bridge.getMaterialHandle(material_asset).?;
    const material_before = materials.getConst(material_handle).?;
    try testing.expectEqual(@as(f32, 0.2), material_before.metallic);
    try testing.expectEqual(texture_id, material_before.base_color_tex);
    try testing.expectEqualSlices(u8, &.{0x11}, gpu.uploaded_markers.items);

    // Replacing the external dependency invalidates its glTF parent. Reloading that parent
    // then refreshes the typed scene sub-assets and lets the bridge update both cached resources.
    try source.put("models/albedo.png", &.{ 0x33, 0x44 });
    try service.reloadUri("memory://models/albedo.png");
    try testing.expect(service.getVersion(scene_handle.raw).? > 1);
    try source.put("models/external.gltf", scene_v2);
    try service.reloadUri("memory://models/external.gltf");
    _ = try bridge.pollEvents(&service, &materials);

    try testing.expectEqual(image_handle, service.dependenciesOf(scene_handle.raw)[0]);
    try testing.expectEqual(texture_asset, service.getSubAsset(scene_handle.raw, "Texture0").?);
    try testing.expectEqual(material_asset, service.getSubAsset(scene_handle.raw, "Material0").?);
    try testing.expectEqual(texture_id, bridge.getTextureId(texture_asset).?);
    try testing.expectEqual(material_handle, bridge.getMaterialHandle(material_asset).?);
    try testing.expectEqual(@as(f32, 0.8), materials.getConst(material_handle).?.metallic);
    try testing.expectEqual(texture_id, materials.getConst(material_handle).?.base_color_tex);
    const second_gpu_texture = bridge.getGpuTextureHandle(texture_id).?;
    try testing.expect(second_gpu_texture != first_gpu_texture);
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x33 }, gpu.uploaded_markers.items);
    try testing.expectEqualSlices(u64, &.{first_gpu_texture}, gpu.destroyed.items);

    // Removing the glTF references on the next parent reload removes their sub-assets and
    // releases the material and GPU texture mappings owned by the bridge.
    try source.put("models/external.gltf", scene_without_assets);
    try service.reloadUri("memory://models/external.gltf");
    _ = try bridge.pollEvents(&service, &materials);
    try testing.expectEqual(@as(usize, 0), service.dependenciesOf(scene_handle.raw).len);
    try testing.expect(service.getSubAsset(scene_handle.raw, "Texture0") == null);
    try testing.expect(service.getSubAsset(scene_handle.raw, "Material0") == null);
    try testing.expect(bridge.getTextureId(texture_asset) == null);
    try testing.expect(bridge.getMaterialHandle(material_asset) == null);
    try testing.expect(materials.getConst(material_handle) == null);
    try testing.expect(bridge.getGpuTextureHandle(texture_id) == null);
    try testing.expectEqualSlices(u64, &.{ first_gpu_texture, second_gpu_texture }, gpu.destroyed.items);
}

test "AssetService.cookAsset + loadCookedBytes round-trips typed gltf.MeshData and GltfMeshAsset preserves skinning" {
    const glb_bytes = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_bytes);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/character.glb", glb_bytes);

    var svc1 = assets.AssetService.init(testing.allocator);
    defer svc1.deinit();
    try svc1.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc1, render_3d.MODULE_OWNER_ID);

    const char_h = try svc1.load(render_3d.gltf.GltfScene, "memory://models/character.glb");

    // Verify GltfMeshAsset preserves skinning & morph target count
    const skin_mesh = svc1.getSubAssetTyped(render_3d.GltfMeshAsset, char_h.raw, "Mesh0/Primitive0/Skin").?;
    const skin_val = skin_mesh.get(&svc1).?;
    try testing.expectEqual(@as(u32, 1), skin_val.morph_target_count);
    try testing.expect(skin_val.joint_indices != null);
    try testing.expect(skin_val.joint_weights != null);
    try testing.expectEqual(@as(u16, 1), skin_val.joint_indices.?[0][1]);
    try testing.expectApproxEqAbs(@as(f32, 0.75), skin_val.joint_weights.?[0][0], 1e-6);

    // Cook & reconstruct MeshData via ZAST
    const mesh0_sub = svc1.getSubAsset(char_h.raw, "Mesh0/Primitive0").?;
    const cooked = try svc1.cookAsset(testing.allocator, mesh0_sub);
    defer testing.allocator.free(cooked);

    var svc2 = assets.AssetService.init(testing.allocator);
    defer svc2.deinit();
    try render_3d.registerGltfLoaders(&svc2, render_3d.MODULE_OWNER_ID);

    const reconstructed = try svc2.loadCookedBytes("memory://cooked/mesh0.zast", cooked);
    const decoded_mesh = svc2.getTyped(render_3d.gltf.MeshData, reconstructed).?;
    try testing.expectEqual(@as(usize, 3), decoded_mesh.vertices.len);
    try testing.expectEqual(@as(usize, 3), decoded_mesh.indices.len);
    try testing.expectApproxEqAbs(@as(f32, 1.0), decoded_mesh.vertices[0].y, 1e-6);
}

test "spawnGltfScene creates ECS hierarchy with SceneInstance, LocalTransform3D, Parent, and MeshRef" {
    const glb_bytes = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_bytes);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/character.glb", glb_bytes);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();

    const char_h = try svc.load(render_3d.gltf.GltfScene, "memory://models/character.glb");
    try bridge.uploadScene(&svc, &mat_reg, char_h.raw);

    var world = engine.World.init(testing.allocator, @bitCast(@as(u64, 1)));
    defer world.deinit();

    try testing.expectEqual(@as(u32, 0), svc.refCount(char_h.raw));
    var instance = try render_3d.spawnGltfScene(testing.allocator, &world, &svc, &bridge, char_h.raw, .{});
    try testing.expectEqual(@as(u32, 1), svc.refCount(char_h.raw));

    const root_ent = instance.root().?;
    try testing.expectEqual(root_ent, instance.findNode("Root").?);
    try testing.expect(instance.findNode("Weapon") != null);
    try testing.expect(instance.findNode("Bone0") != null);
    try testing.expect(instance.findNode("Bone1") != null);
    try testing.expect(instance.findNode("NonExistent") == null);

    {
        var lxf_q = try world.query(.{ .read = .{scene.incremental.LocalTransform3D} });
        defer lxf_q.deinit();
        var node_count: usize = 0;
        var found_weapon_translation = false;
        while (lxf_q.next()) |row| {
            node_count += 1;
            if (@abs(row.read(scene.incremental.LocalTransform3D).translation[0] - 2.0) < 1e-5) {
                found_weapon_translation = true;
            }
        }
        try testing.expectEqual(@as(usize, 4), node_count);
        try testing.expect(found_weapon_translation);
    }

    {
        // One ChildOf edge per child link: the count is the number of parent links in the hierarchy.
        try testing.expectEqual(@as(usize, 2), try world.relations.count(scene.graph.ChildOf));
    }

    {
        var mesh_q = try world.query(.{ .read = .{render_3d.MeshRef} });
        defer mesh_q.deinit();
        var mesh_count: usize = 0;
        while (mesh_q.next()) |row| {
            mesh_count += 1;
            try testing.expect(row.read(render_3d.MeshRef).mesh_asset != 0);
            try testing.expect(row.read(render_3d.MeshRef).material_handle != null);
        }
        try testing.expectEqual(@as(usize, 2), mesh_count);
    }

    instance.deinit(&world, &svc);
    try testing.expectEqual(@as(u32, 0), svc.refCount(char_h.raw));

    {
        var after_q = try world.query(.{ .read = .{scene.incremental.LocalTransform3D} });
        defer after_q.deinit();
        var remaining: usize = 0;
        while (after_q.next()) |_| remaining += 1;
        try testing.expectEqual(@as(usize, 0), remaining);
    }
}

test "glTF semantic validation rejects OOB children, node cycles, invalid skins, and invalid animations" {
    // 1. OOB node.children index
    const oob_child =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "nodes": [{ "children": [5] }]
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, oob_child, null));

    // 2. Cycle in node.children (0 -> 1 -> 0)
    const cycle_nodes =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "nodes": [
        \\    { "children": [1] },
        \\    { "children": [0] }
        \\  ]
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, cycle_nodes, null));

    // 3. OOB skin.joints index
    const oob_joint =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "nodes": [{ "name": "OnlyNode" }],
        \\  "skins": [{ "joints": [0, 3] }]
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, oob_joint, null));

    // 4. OOB skin.skeleton index
    const oob_skeleton =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "nodes": [{ "name": "OnlyNode" }],
        \\  "skins": [{ "skeleton": 2, "joints": [0] }]
        \\}
    ;
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, oob_skeleton, null));

    // 5. Mismatched inverseBindMatrices count (2 matrices for 1 joint)
    var ibm_bin: [128]u8 = @splat(0);
    var ibm_b64_buf: [256]u8 = undefined;
    const ibm_b64 = std.base64.standard.Encoder.encode(&ibm_b64_buf, &ibm_bin);
    const mismatched_ibm = try std.fmt.allocPrint(testing.allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "nodes": [{{ "name": "Joint0" }}],
        \\  "buffers": [{{ "uri": "data:application/octet-stream;base64,{s}", "byteLength": 128 }}],
        \\  "bufferViews": [{{ "buffer": 0, "byteOffset": 0, "byteLength": 128 }}],
        \\  "accessors": [{{ "bufferView": 0, "componentType": 5126, "count": 2, "type": "MAT4" }}],
        \\  "skins": [{{ "joints": [0], "inverseBindMatrices": 0 }}]
        \\}}
    , .{ibm_b64});
    defer testing.allocator.free(mismatched_ibm);
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, mismatched_ibm, null));

    // 6. OOB animation channel sampler & non-monotonic animation timestamps
    var anim_bin: [32]u8 = @splat(0);
    // times: [1.0, 0.5] (non-monotonic!)
    std.mem.writeInt(u32, anim_bin[0..4], @bitCast(@as(f32, 1.0)), .little);
    std.mem.writeInt(u32, anim_bin[4..8], @bitCast(@as(f32, 0.5)), .little);
    var anim_b64_buf: [64]u8 = undefined;
    const anim_b64 = std.base64.standard.Encoder.encode(&anim_b64_buf, &anim_bin);

    const non_monotonic_anim = try std.fmt.allocPrint(testing.allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "nodes": [{{ "name": "N0" }}],
        \\  "buffers": [{{ "uri": "data:application/octet-stream;base64,{s}", "byteLength": 32 }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": 0, "byteLength": 8 }},
        \\    {{ "buffer": 0, "byteOffset": 8, "byteLength": 24 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 2, "type": "SCALAR" }},
        \\    {{ "bufferView": 1, "componentType": 5126, "count": 2, "type": "VEC3" }}
        \\  ],
        \\  "animations": [{{
        \\    "samplers": [{{ "input": 0, "output": 1 }}],
        \\    "channels": [{{ "sampler": 0, "target": {{ "node": 0, "path": "translation" }} }}]
        \\  }}]
        \\}}
    , .{anim_b64});
    defer testing.allocator.free(non_monotonic_anim);
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, non_monotonic_anim, null));

    // Monotonic times [0.0, 1.0], but OOB channel sampler index 4
    std.mem.writeInt(u32, anim_bin[0..4], @bitCast(@as(f32, 0.0)), .little);
    std.mem.writeInt(u32, anim_bin[4..8], @bitCast(@as(f32, 1.0)), .little);
    const anim_b64_ok = std.base64.standard.Encoder.encode(&anim_b64_buf, &anim_bin);

    const oob_sampler_anim = try std.fmt.allocPrint(testing.allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "nodes": [{{ "name": "N0" }}],
        \\  "buffers": [{{ "uri": "data:application/octet-stream;base64,{s}", "byteLength": 32 }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": 0, "byteLength": 8 }},
        \\    {{ "buffer": 0, "byteOffset": 8, "byteLength": 24 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 2, "type": "SCALAR" }},
        \\    {{ "bufferView": 1, "componentType": 5126, "count": 2, "type": "VEC3" }}
        \\  ],
        \\  "animations": [{{
        \\    "samplers": [{{ "input": 0, "output": 1 }}],
        \\    "channels": [{{ "sampler": 4, "target": {{ "node": 0, "path": "translation" }} }}]
        \\  }}]
        \\}}
    , .{anim_b64_ok});
    defer testing.allocator.free(oob_sampler_anim);
    try testing.expectError(error.InvalidGltf, render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, oob_sampler_anim, null));
}

test "P1-02: GltfRuntimeBridge invokes GpuResourceHooks, rolls back on upload failure with .gpu_failed, and destroys on release/unload" {
    const glb_bytes = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_bytes);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/character.glb", glb_bytes);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();

    const MockGpuBackend = struct {
        next_mesh: u64 = 100,
        next_tex: u64 = 200,
        uploaded_meshes: usize = 0,
        destroyed_meshes: usize = 0,
        uploaded_textures: usize = 0,
        destroyed_textures: usize = 0,
        fail_on_mesh_call: ?usize = null,

        fn uploadMesh(ctx: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_on_mesh_call) |fail_idx| {
                if (self.uploaded_meshes == fail_idx) return error.OutOfDeviceMemory;
            }
            self.uploaded_meshes += 1;
            const id = self.next_mesh;
            self.next_mesh += 1;
            return id;
        }
        fn destroyMesh(ctx: *anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed_meshes += 1;
        }
        fn uploadTexture(ctx: *anyopaque, _: *const render_3d.gltf.GltfTexture, img: ?*const render_3d.gltf.GltfImage, _: render_3d.ColorSpace) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try testing.expect(img != null);
            self.uploaded_textures += 1;
            const id = self.next_tex;
            self.next_tex += 1;
            return id;
        }
        fn destroyTexture(ctx: *anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed_textures += 1;
        }
        fn hooks(self: *@This()) render_3d.GpuResourceHooks {
            return .{
                .context = self,
                .upload_mesh = uploadMesh,
                .destroy_mesh = destroyMesh,
                .upload_texture = uploadTexture,
                .destroy_texture = destroyTexture,
            };
        }
    };

    var gpu_be = MockGpuBackend{ .fail_on_mesh_call = 1 };
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(gpu_be.hooks());

    const char_h = try svc.load(render_3d.gltf.GltfScene, "memory://models/character.glb");
    const tex0_sub = svc.getSubAsset(char_h.raw, "Texture0").?;
    const mat0_sub = svc.getSubAsset(char_h.raw, "Material0").?;
    const mesh0_sub = svc.getSubAsset(char_h.raw, "Mesh0/Primitive0").?;
    const mesh1_sub = svc.getSubAsset(char_h.raw, "Mesh1/Primitive0").?;

    // Fail on second mesh upload -> partial uploads (1 texture, 1 material, 1 mesh) must be rolled back!
    try testing.expectError(error.OutOfDeviceMemory, bridge.uploadScene(&svc, &mat_reg, char_h.raw));
    try testing.expectEqual(assets.GpuResidencyState.gpu_failed, svc.getGpuState(char_h.raw).?);
    try testing.expectEqual(assets.GpuResidencyState.gpu_failed, svc.getGpuState(mesh1_sub).?);
    try testing.expectEqual(@as(usize, 1), gpu_be.uploaded_textures);
    try testing.expectEqual(@as(usize, 1), gpu_be.destroyed_textures);
    try testing.expectEqual(@as(usize, 1), gpu_be.uploaded_meshes);
    try testing.expectEqual(@as(usize, 1), gpu_be.destroyed_meshes);
    try testing.expect(bridge.getTextureId(tex0_sub) == null);
    try testing.expect(bridge.getMaterialHandle(mat0_sub) == null);
    try testing.expect(bridge.getMeshId(mesh0_sub) == null);

    // Now succeed on full upload
    gpu_be.fail_on_mesh_call = null;
    try bridge.uploadScene(&svc, &mat_reg, char_h.raw);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(char_h.raw).?);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(mesh0_sub).?);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(mesh1_sub).?);
    try testing.expectEqual(@as(usize, 2), gpu_be.uploaded_textures);
    try testing.expectEqual(@as(usize, 3), gpu_be.uploaded_meshes);

    // releaseScene destroys all 2 meshes and 1 texture
    bridge.releaseScene(&svc, &mat_reg, char_h.raw);
    try testing.expectEqual(@as(usize, 2), gpu_be.destroyed_textures);
    try testing.expectEqual(@as(usize, 3), gpu_be.destroyed_meshes);
    try testing.expectEqual(assets.GpuResidencyState.cpu_only, svc.getGpuState(char_h.raw).?);

    // Re-upload and verify unload (.removed event) triggers destroy_mesh / destroy_texture
    try bridge.uploadScene(&svc, &mat_reg, char_h.raw);
    try testing.expect(try svc.unload(mesh0_sub));
    _ = try bridge.pollEvents(&svc, &mat_reg);
    try testing.expectEqual(@as(usize, 4), gpu_be.destroyed_meshes);
}

test "P1-03: spawnGltfScene filters by scene_index and rolls back transactionally on OOM" {
    // Build a 2-scene glTF where scene 0 contains a house, door, and collider marker while scene 1 has a forest tree.
    const multi_scene_gltf =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "scene": 0,
        \\  "scenes": [
        \\    { "name": "Main", "nodes": [0] },
        \\    { "name": "Extra", "nodes": [2] }
        \\  ],
        \\  "nodes": [
        \\    { "name": "MainRoot", "children": [1, 3], "extras": { "zengy": { "schema": "zengy.scene/1", "stable_id": "village.house.root", "role": "house-anchor" }, "game": { "kind": "house" } } },
        \\    { "name": "MainChild", "extras": { "zengy": { "schema": "zengy.scene/1", "stable_id": "village.house.door", "role": "door-anchor" }, "game": { "kind": "door" } } },
        \\    { "name": "UnrelatedNode", "extras": { "zengy": { "schema": "zengy.scene/1", "stable_id": "village.forest.tree" }, "game": { "kind": "tree" } } },
        \\    { "name": "HouseCollider", "translation": [0.25, 1.5, -0.5], "scale": [2, 1, 2], "extras": { "zengy": { "schema": "zengy.scene/1", "stable_id": "village.house.collider", "role": "collision-proxy" }, "game": { "kind": "collision-proxy", "shape": "box" } } }
        \\  ]
        \\}
    ;

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/multi.gltf", multi_scene_gltf);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();

    const sc_h = try svc.load(render_3d.gltf.GltfScene, "memory://models/multi.gltf");

    var world = engine.World.init(testing.allocator, @bitCast(@as(u64, 1)));
    defer world.deinit();

    // Default scene (0) spawns only the house subtree, NOT the forest tree.
    var import_state = MetadataImportState{};
    var inst0 = try render_3d.spawnGltfScene(testing.allocator, &world, &svc, &bridge, sc_h.raw, .{
        .asset_uri = "memory://models/multi.gltf",
        .node_importer = .{ .context = &import_state, .import_node = importSceneMarker },
    });
    try testing.expect(inst0.findNode("MainRoot") != null);
    try testing.expect(inst0.findNode("MainChild") != null);
    try testing.expect(inst0.findNode("HouseCollider") != null);
    try testing.expect(inst0.findNode("UnrelatedNode") == null);
    try testing.expect(inst0.findNodeByStableId("village.house.root") != null);
    try testing.expect(inst0.findNodeByStableId("village.house.door") != null);
    try testing.expect(inst0.findNodeByStableId("village.house.collider") != null);
    try testing.expect(inst0.findNodeByStableId("village.forest.tree") == null);
    try testing.expectEqual(@as(usize, 3), import_state.count);
    const imported_root = inst0.findNodeByStableId("village.house.root").?;
    try testing.expect(world.getConst(imported_root, ImportedSceneMarker) != null);
    const imported_collider = inst0.findNodeByStableId("village.house.collider").?;
    const collider_transform = world.getConst(imported_collider, scene.incremental.LocalTransform3D).?;
    try testing.expectEqual(imported_root, scene.graph.parentView(&world, imported_collider).?.entity);
    try testing.expectApproxEqAbs(@as(f32, 0.25), collider_transform.translation[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.5), collider_transform.translation[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -0.5), collider_transform.translation[2], 1e-5);
    try testing.expectEqual(@as([3]f32, .{ 2, 1, 2 }), collider_transform.scale);
    try testing.expectEqual(@as(u32, 1), svc.refCount(sc_h.raw));
    inst0.deinit(&world, &svc);
    try testing.expectEqual(@as(u32, 0), svc.refCount(sc_h.raw));

    var forest_state = MetadataImportState{};
    var forest = try render_3d.spawnGltfScene(testing.allocator, &world, &svc, &bridge, sc_h.raw, .{
        .scene_index = 1,
        .asset_uri = "memory://models/multi.gltf",
        .node_importer = .{ .context = &forest_state, .import_node = importSceneMarker },
    });
    try testing.expect(forest.findNodeByStableId("village.forest.tree") != null);
    try testing.expect(forest.findNodeByStableId("village.house.root") == null);
    try testing.expectEqual(@as(usize, 1), forest_state.count);
    forest.deinit(&world, &svc);
    try testing.expectEqual(@as(u32, 0), svc.refCount(sc_h.raw));

    // FailingAllocator sweep: verify 0 leaked entities and refCount == 0 on every OOM point
    var fail_idx: usize = 0;
    while (fail_idx < 16) : (fail_idx += 1) {
        var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_idx });
        if (render_3d.spawnGltfScene(fa.allocator(), &world, &svc, &bridge, sc_h.raw, .{})) |inst_val| {
            var inst = inst_val;
            inst.deinit(&world, &svc);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(u32, 0), svc.refCount(sc_h.raw));
            var leak_q = try world.query(.{ .read = .{scene.incremental.LocalTransform3D} });
            defer leak_q.deinit();
            try testing.expect(leak_q.next() == null);
        }
    }
}

fn buildHotReloadableGlb(allocator: std.mem.Allocator, base_color_r: f32) ![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    for ([_]f32{ 0, 1, 0, -1, -1, 0, 1, -1, 0 }) |f| try appendF32(&bin, allocator, f);
    try appendU16(&bin, allocator, 0);
    try appendU16(&bin, allocator, 1);
    try appendU16(&bin, allocator, 2);
    try bin.appendSlice(allocator, &.{ 0, 0 });

    const json = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "scene": 0,
        \\  "scenes": [{{ "nodes": [0] }}],
        \\  "nodes": [{{ "name": "MeshNode", "mesh": 0 }}],
        \\  "buffers": [{{ "byteLength": {d} }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 36, "byteLength": 6 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR" }}
        \\  ],
        \\  "materials": [{{
        \\    "name": "Mat0",
        \\    "pbrMetallicRoughness": {{ "baseColorFactor": [{d:.3}, 0.2, 0.2, 1.0], "metallicFactor": 0.5, "roughnessFactor": 0.5 }}
        \\  }}],
        \\  "meshes": [{{
        \\    "name": "M0",
        \\    "primitives": [{{ "attributes": {{ "POSITION": 0 }}, "indices": 1, "material": 0 }}]
        \\  }}]
        \\}}
    , .{ bin.items.len, base_color_r });
    defer allocator.free(json);

    const json_pad = (4 - (json.len % 4)) % 4;
    const json_chunk_len: u32 = @intCast(json.len + json_pad);
    const bin_chunk_len: u32 = @intCast(bin.items.len);
    const total_len: u32 = 12 + 8 + json_chunk_len + 8 + bin_chunk_len;

    var glb: std.ArrayList(u8) = .empty;
    errdefer glb.deinit(allocator);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_MAGIC);
    try appendU32(&glb, allocator, 2);
    try appendU32(&glb, allocator, total_len);
    try appendU32(&glb, allocator, json_chunk_len);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_CHUNK_JSON);
    try glb.appendSlice(allocator, json);
    for (0..json_pad) |_| try glb.append(allocator, ' ');
    try appendU32(&glb, allocator, bin_chunk_len);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_CHUNK_BIN);
    try glb.appendSlice(allocator, bin.items);
    return try glb.toOwnedSlice(allocator);
}

test "P1-01: hot reload with GpuResourceHooks preserves logical MeshRef IDs and MaterialHandles while replacing GPU handles" {
    const glb_v1 = try buildHotReloadableGlb(testing.allocator, 0.1);
    defer testing.allocator.free(glb_v1);
    const glb_v2 = try buildHotReloadableGlb(testing.allocator, 0.9);
    defer testing.allocator.free(glb_v2);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/prop.glb", glb_v1);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();

    const MockGpu = struct {
        next_mesh: u64 = 500,
        next_tex: u64 = 900,
        uploaded_meshes: usize = 0,
        destroyed_meshes: usize = 0,
        last_destroyed_mesh: u64 = 0,

        fn uploadMesh(ctx: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.uploaded_meshes += 1;
            const h = self.next_mesh;
            self.next_mesh += 1;
            return h;
        }
        fn destroyMesh(ctx: *anyopaque, h: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed_meshes += 1;
            self.last_destroyed_mesh = h;
        }
        fn uploadTex(ctx: *anyopaque, _: *const render_3d.gltf.GltfTexture, _: ?*const render_3d.gltf.GltfImage, _: render_3d.ColorSpace) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const h = self.next_tex;
            self.next_tex += 1;
            return h;
        }
        fn destroyTex(_: *anyopaque, _: u64) void {}
        fn hooks(self: *@This()) render_3d.GpuResourceHooks {
            return .{
                .context = self,
                .upload_mesh = uploadMesh,
                .destroy_mesh = destroyMesh,
                .upload_texture = uploadTex,
                .destroy_texture = destroyTex,
            };
        }
    };

    var gpu = MockGpu{};
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(gpu.hooks());

    const sc_h = try svc.load(render_3d.gltf.GltfScene, "memory://models/prop.glb");
    try bridge.uploadScene(&svc, &mat_reg, sc_h.raw);
    _ = try bridge.pollEvents(&svc, &mat_reg);

    var world = engine.World.init(testing.allocator, @bitCast(@as(u64, 1)));
    defer world.deinit();

    var inst = try render_3d.spawnGltfScene(testing.allocator, &world, &svc, &bridge, sc_h.raw, .{});
    defer inst.deinit(&world, &svc);

    const mesh_ent = inst.findNode("MeshNode").?;
    const mesh_ref_before = world.getConst(mesh_ent, render_3d.MeshRef).?.*;
    const mesh0_sub = svc.getSubAsset(sc_h.raw, "Mesh0/Primitive0").?;
    const mat0_sub = svc.getSubAsset(sc_h.raw, "Material0").?;

    try testing.expectEqual(bridge.getMeshId(mesh0_sub).?, mesh_ref_before.mesh_asset);
    try testing.expectEqual(bridge.getMaterialHandle(mat0_sub).?, mesh_ref_before.material_handle.?);
    const gpu_h_before = bridge.getGpuMeshHandle(mesh_ref_before.mesh_asset).?;
    try testing.expectEqual(@as(u64, 500), gpu_h_before);
    try testing.expectApproxEqAbs(@as(f32, 0.1), mat_reg.getConst(mesh_ref_before.material_handle.?).?.base_color[0], 1e-3);

    // Hot-reload the GLB
    try mem_src.put("models/prop.glb", glb_v2);
    try svc.reloadUri("memory://models/prop.glb");
    _ = try bridge.pollEvents(&svc, &mat_reg);

    // Old GPU handle destroyed, new GPU handle uploaded once
    try testing.expectEqual(@as(usize, 1), gpu.destroyed_meshes);
    try testing.expectEqual(gpu_h_before, gpu.last_destroyed_mesh);
    try testing.expectEqual(@as(usize, 2), gpu.uploaded_meshes);

    // Entity's MeshRef remains valid and points to the same logical mesh ID and MaterialHandle,
    // which now resolve to the updated GPU mesh handle and updated material properties.
    const mesh_ref_after = world.getConst(mesh_ent, render_3d.MeshRef).?;
    try testing.expectEqual(mesh_ref_before.mesh_asset, mesh_ref_after.mesh_asset);
    try testing.expectEqual(mesh_ref_before.material_handle.?, mesh_ref_after.material_handle.?);
    try testing.expectEqual(bridge.getMeshId(mesh0_sub).?, mesh_ref_after.mesh_asset);
    try testing.expectEqual(bridge.getMaterialHandle(mat0_sub).?, mesh_ref_after.material_handle.?);

    const gpu_h_after = bridge.getGpuMeshHandle(mesh_ref_after.mesh_asset).?;
    try testing.expectEqual(@as(u64, 501), gpu_h_after);
    try testing.expectApproxEqAbs(@as(f32, 0.9), mat_reg.getConst(mesh_ref_after.material_handle.?).?.base_color[0], 1e-3);
}

test "P1-02: uploadScene keeps .cpu_only without gpu_hooks, sets .gpu_ready with gpu_hooks, and setGpuHooks rejects swap while active" {
    const glb_bytes = try buildHotReloadableGlb(testing.allocator, 0.5);
    defer testing.allocator.free(glb_bytes);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/prop.glb", glb_bytes);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();

    const sc_h = try svc.load(render_3d.gltf.GltfScene, "memory://models/prop.glb");
    const mesh0_sub = svc.getSubAsset(sc_h.raw, "Mesh0/Primitive0").?;

    // 1. Without gpu_hooks: uploadScene keeps .cpu_only
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.uploadScene(&svc, &mat_reg, sc_h.raw);
    try testing.expectEqual(assets.GpuResidencyState.cpu_only, svc.getGpuState(sc_h.raw).?);
    try testing.expectEqual(assets.GpuResidencyState.cpu_only, svc.getGpuState(mesh0_sub).?);
    bridge.releaseScene(&svc, &mat_reg, sc_h.raw);

    // 2. With gpu_hooks: uploadScene marks .gpu_ready, and setGpuHooks rejects swap while active
    const DummyGpu = struct {
        destroyed: usize = 0,
        fn uploadMesh(_: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
            return 42;
        }
        fn destroyMesh(ctx: *anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed += 1;
        }
        fn uploadTex(_: *anyopaque, _: *const render_3d.gltf.GltfTexture, _: ?*const render_3d.gltf.GltfImage, _: render_3d.ColorSpace) anyerror!u64 {
            return 99;
        }
        fn destroyTex(_: *anyopaque, _: u64) void {}
        fn hooks(self: *@This()) render_3d.GpuResourceHooks {
            return .{
                .context = self,
                .upload_mesh = uploadMesh,
                .destroy_mesh = destroyMesh,
                .upload_texture = uploadTex,
                .destroy_texture = destroyTex,
            };
        }
    };

    var dummy = DummyGpu{};
    try bridge.setGpuHooks(dummy.hooks());
    try bridge.uploadScene(&svc, &mat_reg, sc_h.raw);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(sc_h.raw).?);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(mesh0_sub).?);

    // Rejects swap while GPU resources are active
    try testing.expectError(error.ActiveGpuResources, bridge.setGpuHooks(null));

    // Succeeds after releaseScene destroys active GPU resources
    bridge.releaseScene(&svc, &mat_reg, sc_h.raw);
    try testing.expectEqual(@as(usize, 1), dummy.destroyed);
    try bridge.setGpuHooks(null);
}

test "P1-05: SceneInstance.getNodeEntity returns exact EntityHandle for spawned nodes and null for unspawned or OOB indices" {
    const multi_scene_gltf =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "scene": 0,
        \\  "scenes": [
        \\    { "name": "Main", "nodes": [0] },
        \\    { "name": "Extra", "nodes": [2] }
        \\  ],
        \\  "nodes": [
        \\    { "name": "MainRoot", "children": [1] },
        \\    { "name": "MainChild" },
        \\    { "name": "UnrelatedNode" }
        \\  ]
        \\}
    ;

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/multi_nodes.gltf", multi_scene_gltf);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();

    const sc_h = try svc.load(render_3d.gltf.GltfScene, "memory://models/multi_nodes.gltf");

    var world = engine.World.init(testing.allocator, @bitCast(@as(u64, 1)));
    defer world.deinit();

    var inst = try render_3d.spawnGltfScene(testing.allocator, &world, &svc, &bridge, sc_h.raw, .{});
    defer inst.deinit(&world, &svc);

    try testing.expectEqual(inst.findNode("MainRoot").?, inst.getNodeEntity(0).?);
    try testing.expectEqual(inst.findNode("MainChild").?, inst.getNodeEntity(1).?);
    try testing.expect(inst.getNodeEntity(2) == null);
    try testing.expect(inst.getNodeEntity(99) == null);
}

fn buildScaledTestGlb(allocator: std.mem.Allocator, scale: f32) ![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    for ([_]f32{ 0, scale, 0, -scale, -scale, 0, scale, -scale, 0 }) |f| try appendF32(&bin, allocator, f);
    try appendU16(&bin, allocator, 0);
    try appendU16(&bin, allocator, 1);
    try appendU16(&bin, allocator, 2);
    try bin.appendSlice(allocator, &.{ 0, 0 });

    const json = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "scene": 0,
        \\  "scenes": [{{ "nodes": [0] }}],
        \\  "nodes": [{{ "name": "MeshNode", "mesh": 0 }}],
        \\  "buffers": [{{ "byteLength": {d} }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 36, "byteLength": 6 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR" }}
        \\  ],
        \\  "meshes": [{{
        \\    "name": "M0",
        \\    "primitives": [{{ "attributes": {{ "POSITION": 0 }}, "indices": 1 }}]
        \\  }}]
        \\}}
    , .{bin.items.len});
    defer allocator.free(json);

    const json_pad = (4 - (json.len % 4)) % 4;
    const json_chunk_len: u32 = @intCast(json.len + json_pad);
    const bin_chunk_len: u32 = @intCast(bin.items.len);
    const total_len: u32 = 12 + 8 + json_chunk_len + 8 + bin_chunk_len;

    var glb: std.ArrayList(u8) = .empty;
    errdefer glb.deinit(allocator);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_MAGIC);
    try appendU32(&glb, allocator, 2);
    try appendU32(&glb, allocator, total_len);
    try appendU32(&glb, allocator, json_chunk_len);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_CHUNK_JSON);
    try glb.appendSlice(allocator, json);
    for (0..json_pad) |_| try glb.append(allocator, ' ');
    try appendU32(&glb, allocator, bin_chunk_len);
    try appendU32(&glb, allocator, render_3d.gltf.GLB_CHUNK_BIN);
    try glb.appendSlice(allocator, bin.items);
    return try glb.toOwnedSlice(allocator);
}

test "P1-02 (audit 4): extract3DSystem resolves bridge logical IDs to GPU handles and tags logical IDs with namespace bit" {
    const glb_bytes = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_bytes);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/char.glb", glb_bytes);

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(scene.module());
    try app.registerModule(assets.module());
    try app.registerModule(render_3d.module());
    try app.initialize();

    const asset_svc = app.resources.get(assets.AssetService).?;
    try asset_svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const mat_reg = app.resources.get(pbr.MaterialRegistry).?;

    const MockGpu = struct {
        next_mesh: u64 = 700,
        next_tex: u64 = 800,
        fn uploadMesh(ctx: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const h = self.next_mesh;
            self.next_mesh += 1;
            return h;
        }
        fn destroyMesh(_: *anyopaque, _: u64) void {}
        fn uploadTex(ctx: *anyopaque, _: *const render_3d.gltf.GltfTexture, _: ?*const render_3d.gltf.GltfImage, _: render_3d.ColorSpace) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const h = self.next_tex;
            self.next_tex += 1;
            return h;
        }
        fn destroyTex(_: *anyopaque, _: u64) void {}
        fn hooks(self: *@This()) render_3d.GpuResourceHooks {
            return .{
                .context = self,
                .upload_mesh = uploadMesh,
                .destroy_mesh = destroyMesh,
                .upload_texture = uploadTex,
                .destroy_texture = destroyTex,
            };
        }
    };

    var gpu = MockGpu{};
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(gpu.hooks());

    const sc_h = try asset_svc.load(render_3d.gltf.GltfScene, "memory://models/char.glb");
    try bridge.uploadScene(asset_svc, mat_reg, sc_h.raw);

    const mesh0_sub = asset_svc.getSubAsset(sc_h.raw, "Mesh0/Primitive0").?;
    const tex0_sub = asset_svc.getSubAsset(sc_h.raw, "Texture0").?;
    const logical_mesh_id = bridge.getMeshId(mesh0_sub).?;
    const logical_tex_id = bridge.getTextureId(tex0_sub).?;
    try testing.expect((logical_mesh_id & render_3d.BRIDGE_ID_NAMESPACE_BIT) != 0);
    try testing.expect((logical_tex_id & render_3d.BRIDGE_ID_NAMESPACE_BIT) != 0);
    try testing.expect(logical_mesh_id != 1 and logical_mesh_id != 2);

    const gpu_mesh_h = bridge.getGpuMeshHandle(logical_mesh_id).?;
    try testing.expectEqual(@as(u64, 700), gpu_mesh_h);

    const r3d = app.resources.get(render_3d.Render3DService).?;
    r3d.setGltfBridge(&bridge);

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{});
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 6 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    var inst = try render_3d.spawnGltfScene(testing.allocator, &app.world, asset_svc, &bridge, sc_h.raw, .{});
    defer inst.deinit(&app.world, asset_svc);

    // Move Weapon node behind the camera so it is culled into shadow_casters.
    const weapon_ent = inst.findNode("Weapon").?;
    try app.world.set(weapon_ent, scene.incremental.LocalTransform3D, .{ .translation = .{ 0, 0, 30 } });

    try app.tick(1.0 / 60.0);

    try testing.expectEqual(@as(usize, 1), r3d.extracted_draws.items.len);
    try testing.expectEqual(gpu_mesh_h, r3d.extracted_draws.items[0].mesh_asset);
    try testing.expectEqual(@as(usize, 1), r3d.shadow_casters.items.len);
    const mesh1_sub = asset_svc.getSubAsset(sc_h.raw, "Mesh1/Primitive0").?;
    const gpu_mesh1_h = bridge.getGpuMeshHandle(bridge.getMeshId(mesh1_sub).?).?;
    try testing.expectEqual(gpu_mesh1_h, r3d.shadow_casters.items[0].mesh_asset);
}

test "P1-03 (audit 4): failed .modified hot reload keeps old GPU mesh handle intact and undestroyed" {
    const glb_v1 = try buildScaledTestGlb(testing.allocator, 1.0);
    defer testing.allocator.free(glb_v1);
    const glb_v2 = try buildScaledTestGlb(testing.allocator, 2.0);
    defer testing.allocator.free(glb_v2);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/prop.glb", glb_v1);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();

    const MockGpu = struct {
        next_mesh: u64 = 500,
        destroyed_meshes: usize = 0,
        fail_upload: bool = false,

        fn uploadMesh(ctx: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_upload) return error.OutOfDeviceMemory;
            const h = self.next_mesh;
            self.next_mesh += 1;
            return h;
        }
        fn destroyMesh(ctx: *anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed_meshes += 1;
        }
        fn uploadTex(_: *anyopaque, _: *const render_3d.gltf.GltfTexture, _: ?*const render_3d.gltf.GltfImage, _: render_3d.ColorSpace) anyerror!u64 {
            return 1;
        }
        fn destroyTex(_: *anyopaque, _: u64) void {}
        fn hooks(self: *@This()) render_3d.GpuResourceHooks {
            return .{
                .context = self,
                .upload_mesh = uploadMesh,
                .destroy_mesh = destroyMesh,
                .upload_texture = uploadTex,
                .destroy_texture = destroyTex,
            };
        }
    };

    var gpu = MockGpu{};
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(gpu.hooks());

    const sc_h = try svc.load(render_3d.gltf.GltfScene, "memory://models/prop.glb");
    try bridge.uploadScene(&svc, &mat_reg, sc_h.raw);
    _ = try bridge.pollEvents(&svc, &mat_reg);

    const mesh0_sub = svc.getSubAsset(sc_h.raw, "Mesh0/Primitive0").?;
    const logical_id = bridge.getMeshId(mesh0_sub).?;
    const old_gpu_h = bridge.getGpuMeshHandle(logical_id).?;
    try testing.expectEqual(@as(u64, 500), old_gpu_h);

    // Fail the next upload during hot reload
    gpu.fail_upload = true;
    try mem_src.put("models/prop.glb", glb_v2);
    try svc.reloadUri("memory://models/prop.glb");
    _ = try bridge.pollEvents(&svc, &mat_reg);

    try testing.expectEqual(@as(usize, 0), gpu.destroyed_meshes);
    try testing.expectEqual(old_gpu_h, bridge.getGpuMeshHandle(logical_id).?);
    try testing.expectEqual(assets.GpuResidencyState.gpu_failed, svc.getGpuState(mesh0_sub).?);
}

test "P1-04 (audit 4): hot reload updates live mesh_bounds reflected in Render3DService.extracted_draws" {
    const glb_v1 = try buildScaledTestGlb(testing.allocator, 1.0);
    defer testing.allocator.free(glb_v1);
    const glb_v2 = try buildScaledTestGlb(testing.allocator, 5.0);
    defer testing.allocator.free(glb_v2);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/scalable.glb", glb_v1);

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(scene.module());
    try app.registerModule(assets.module());
    try app.registerModule(render_3d.module());
    try app.initialize();

    const asset_svc = app.resources.get(assets.AssetService).?;
    try asset_svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const mat_reg = app.resources.get(pbr.MaterialRegistry).?;

    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();

    const sc_h = try asset_svc.load(render_3d.gltf.GltfScene, "memory://models/scalable.glb");
    try bridge.uploadScene(asset_svc, mat_reg, sc_h.raw);
    _ = try bridge.pollEvents(asset_svc, mat_reg);

    const r3d = app.resources.get(render_3d.Render3DService).?;
    r3d.setGltfBridge(&bridge);

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{});
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 20 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    var inst = try render_3d.spawnGltfScene(testing.allocator, &app.world, asset_svc, &bridge, sc_h.raw, .{});
    defer inst.deinit(&app.world, asset_svc);

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(usize, 1), r3d.extracted_draws.items.len);
    const radius_before = r3d.extracted_draws.items[0].bounds_radius;
    try testing.expect(radius_before > 1.0 and radius_before < 2.0);

    // Hot-reload with 5x larger mesh
    try mem_src.put("models/scalable.glb", glb_v2);
    try asset_svc.reloadUri("memory://models/scalable.glb");
    _ = try bridge.pollEvents(asset_svc, mat_reg);

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(usize, 1), r3d.extracted_draws.items.len);
    const radius_after = r3d.extracted_draws.items[0].bounds_radius;
    try testing.expectApproxEqRel(radius_before * 5.0, radius_after, 1e-4);
}

test "P1-01 (audit 5): extract3DSystem resolves all 5 logical texture IDs while keeping MaterialRegistry logical" {
    const allocator = std.testing.allocator;
    var app = engine.App.init(allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());
    try app.tick(1.0 / 60.0);

    var bridge = app.resources.get(render_3d.GltfRuntimeBridge).?;
    const logical_base: u64 = render_3d.BRIDGE_ID_NAMESPACE_BIT | 101;
    const logical_norm: u64 = render_3d.BRIDGE_ID_NAMESPACE_BIT | 102;
    const logical_mr: u64 = render_3d.BRIDGE_ID_NAMESPACE_BIT | 103;
    const logical_ao: u64 = render_3d.BRIDGE_ID_NAMESPACE_BIT | 104;
    const logical_emissive: u64 = render_3d.BRIDGE_ID_NAMESPACE_BIT | 105;

    try bridge.gpu_texture_handles.put(allocator, logical_base, 9001);
    try bridge.gpu_texture_handles.put(allocator, logical_norm, 9002);
    try bridge.gpu_texture_handles.put(allocator, logical_mr, 9003);
    try bridge.gpu_texture_handles.put(allocator, logical_ao, 9004);
    try bridge.gpu_texture_handles.put(allocator, logical_emissive, 9005);

    const mat_reg = app.resources.get(render_3d.pbr.MaterialRegistry).?;
    const mat_handle = try mat_reg.add(.{
        .base_color_tex = logical_base,
        .normal_tex = logical_norm,
        .metallic_roughness_tex = logical_mr,
        .ao_tex = logical_ao,
        .emissive_tex = logical_emissive,
    });

    const cam_ent = try app.world.spawn();
    try app.world.set(cam_ent, camera.Camera, .{
        .target = .primary_window,
    });
    try app.world.set(cam_ent, camera.Projection, .{ .perspective = .{} });

    const mesh_ent = try app.world.spawn();
    try app.world.set(mesh_ent, render_3d.Transform3D, .{});
    try app.world.set(mesh_ent, render_3d.MeshRef, .{
        .mesh_asset = 1,
        .material_handle = mat_handle,
    });

    try app.tick(1.0 / 60.0);

    const svc = app.resources.get(render_3d.Render3DService).?;
    try std.testing.expectEqual(@as(usize, 1), svc.extracted_draws.items.len);
    const resolved = svc.extracted_draws.items[0].resolved_material.?;
    try std.testing.expectEqual(@as(u64, 9001), resolved.base_color_tex);
    try std.testing.expectEqual(@as(u64, 9002), resolved.normal_tex);
    try std.testing.expectEqual(@as(u64, 9003), resolved.metallic_roughness_tex);
    try std.testing.expectEqual(@as(u64, 9004), resolved.ao_tex);
    try std.testing.expectEqual(@as(u64, 9005), resolved.emissive_tex);

    // Also verify that submitLitMesh on the PBR backend receives the resolved GPU texture handles.
    const CaptureBackend = struct {
        captured_mat: ?render_3d.pbr.StandardMaterial = null,
        fn begin(_: *anyopaque, _: *const render_3d.pbr.ExtractedPbrFrame) anyerror!void {}
        fn submit(
            ctx: *anyopaque,
            _: u64,
            _: u64,
            _: [16]f32,
            _: [16]f32,
            material: render_3d.pbr.StandardMaterial,
            _: [4]f32,
        ) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.captured_mat = material;
        }
        fn end(_: *anyopaque) anyerror!void {}
    };
    var cap = CaptureBackend{};
    svc.setPbrBackend(.{
        .ctx = &cap,
        .beginPbrFrame = CaptureBackend.begin,
        .submitLitMesh = CaptureBackend.submit,
        .endPbrFrame = CaptureBackend.end,
    });
    defer svc.setPbrBackend(null);

    try app.tick(1.0 / 60.0);
    const submitted = cap.captured_mat.?;
    try std.testing.expectEqual(@as(u64, 9001), submitted.base_color_tex);
    try std.testing.expectEqual(@as(u64, 9002), submitted.normal_tex);
    try std.testing.expectEqual(@as(u64, 9003), submitted.metallic_roughness_tex);
    try std.testing.expectEqual(@as(u64, 9004), submitted.ao_tex);
    try std.testing.expectEqual(@as(u64, 9005), submitted.emissive_tex);

    // MaterialRegistry must retain the original logical texture IDs for hot reload stability.
    const stored = mat_reg.getConst(mat_handle).?;
    try std.testing.expectEqual(logical_base, stored.base_color_tex);
    try std.testing.expectEqual(logical_norm, stored.normal_tex);
    try std.testing.expectEqual(logical_mr, stored.metallic_roughness_tex);
    try std.testing.expectEqual(logical_ao, stored.ao_tex);
    try std.testing.expectEqual(logical_emissive, stored.emissive_tex);
}

test "P1-02 (audit 5): render_3d.module() auto-initializes GltfRuntimeBridge and processes AssetEvents via EventBus without draining AssetService" {
    const allocator = std.testing.allocator;
    var app = engine.App.init(allocator, .{});
    defer app.deinit();

    const asset_svc = assets.AssetService.init(allocator);
    try app.resources.insert(assets.AssetService, asset_svc);

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());
    try app.tick(1.0 / 60.0);

    try std.testing.expect(app.resources.contains(render_3d.GltfRuntimeBridge));
    const svc = app.resources.get(render_3d.Render3DService).?;
    try std.testing.expect(svc.gltf_bridge != null);

    // Emit an AssetEvent with EventBus bound and verify extract3DSystem processes it
    // without destructively draining AssetService's event_queue.
    const svc_ptr = app.resources.get(assets.AssetService).?;
    svc_ptr.event_queue.emit(&app.events, .invalidated, .{ .index = 99999, .generation = 1 }, "test/auto_drain.gltf", 1, null);

    try app.tick(1.0 / 60.0);
    var remaining: std.ArrayList(assets.AssetEvent) = .empty;
    defer remaining.deinit(allocator);
    try svc_ptr.drainEvents(&remaining);
    try std.testing.expectEqual(@as(usize, 1), remaining.items.len);
}

test "P1-02/P1-03 (audit 8): same texture in sRGB and linear gets distinct GPU handles and preserves ColorSpace on hot reload" {
    const allocator = std.testing.allocator;
    var asset_svc = assets.AssetService.init(allocator);
    defer asset_svc.deinit();

    var mat_reg = try render_3d.pbr.MaterialRegistry.init(allocator);
    defer mat_reg.deinit();

    const MockHooks = struct {
        next_gpu_id: u64 = 100,
        uploaded_color_spaces: std.ArrayList(render_3d.ColorSpace) = .empty,
        destroyed_textures: std.ArrayList(u64) = .empty,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.uploaded_color_spaces.deinit(alloc);
            self.destroyed_textures.deinit(alloc);
        }

        fn uploadMesh(_: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
            return 1;
        }
        fn destroyMesh(_: *anyopaque, _: u64) void {}

        fn uploadTexture(ctx: *anyopaque, _: *const render_3d.gltf.GltfTexture, _: ?*const render_3d.gltf.GltfImage, color_space: render_3d.ColorSpace) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.uploaded_color_spaces.append(std.testing.allocator, color_space);
            const id = self.next_gpu_id;
            self.next_gpu_id += 1;
            return id;
        }

        fn destroyTexture(ctx: *anyopaque, gpu_h: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed_textures.append(std.testing.allocator, gpu_h) catch {};
        }

        fn hooks(self: *@This()) render_3d.GpuResourceHooks {
            return .{
                .context = self,
                .upload_mesh = uploadMesh,
                .destroy_mesh = destroyMesh,
                .upload_texture = uploadTexture,
                .destroy_texture = destroyTexture,
            };
        }
    };

    var mock = MockHooks{};
    defer mock.deinit(allocator);

    var bridge = render_3d.GltfRuntimeBridge.init(allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(mock.hooks());

    var mem_src = assets.MemoryAssetSource.init(allocator);
    defer mem_src.deinit();

    const gltf_json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "textures": [ {} ],
        \\  "materials": [
        \\    {
        \\      "pbrMetallicRoughness": {
        \\        "baseColorTexture": { "index": 0 }
        \\      },
        \\      "normalTexture": { "index": 0 }
        \\    }
        \\  ]
        \\}
    ;
    try mem_src.put("shared_tex.gltf", gltf_json);
    try asset_svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&asset_svc, render_3d.MODULE_OWNER_ID);

    const scene_h = try asset_svc.load(render_3d.gltf.GltfScene, "memory://shared_tex.gltf");
    try bridge.uploadScene(&asset_svc, &mat_reg, scene_h.raw);

    const mat_sub = asset_svc.getSubAsset(scene_h.raw, "Material0").?;
    const mat_handle = bridge.getMaterialHandle(mat_sub).?;
    const std_mat = mat_reg.getConst(mat_handle).?;
    try std.testing.expect(std_mat.base_color_tex != 0);
    try std.testing.expect(std_mat.normal_tex != 0);
    try std.testing.expect(std_mat.base_color_tex != std_mat.normal_tex);

    const gpu_srgb_1 = bridge.getGpuTextureHandle(std_mat.base_color_tex).?;
    const gpu_lin_1 = bridge.getGpuTextureHandle(std_mat.normal_tex).?;
    try std.testing.expect(gpu_srgb_1 != gpu_lin_1);
    try std.testing.expectEqual(@as(usize, 2), mock.uploaded_color_spaces.items.len);
    try std.testing.expectEqual(render_3d.ColorSpace.linear, mock.uploaded_color_spaces.items[0]);
    try std.testing.expectEqual(render_3d.ColorSpace.srgb, mock.uploaded_color_spaces.items[1]);

    // Hot-reload Texture0 via .modified event and verify both ColorSpaces are preserved.
    const tex_sub = asset_svc.getSubAsset(scene_h.raw, "Texture0").?;
    try mem_src.put("shared_tex.gltf", gltf_json);
    _ = try asset_svc.pollHotReload();

    const evs = [_]assets.AssetEvent{.{
        .kind = .modified,
        .handle = tex_sub,
        .uri = "memory://shared_tex.gltf#Texture0",
        .version = 2,
    }};
    bridge.processEvents(&asset_svc, &mat_reg, &evs);

    try std.testing.expectEqual(@as(usize, 4), mock.uploaded_color_spaces.items.len);
    try std.testing.expectEqual(render_3d.ColorSpace.srgb, mock.uploaded_color_spaces.items[2]);
    try std.testing.expectEqual(render_3d.ColorSpace.linear, mock.uploaded_color_spaces.items[3]);

    const gpu_srgb_2 = bridge.getGpuTextureHandle(std_mat.base_color_tex).?;
    const gpu_lin_2 = bridge.getGpuTextureHandle(std_mat.normal_tex).?;
    try std.testing.expect(gpu_srgb_2 != gpu_srgb_1);
    try std.testing.expect(gpu_lin_2 != gpu_lin_1);
    try std.testing.expect(gpu_srgb_2 != gpu_lin_2);
    try std.testing.expectEqual(@as(usize, 2), mock.destroyed_textures.items.len);
}

test "P1 (audit 9): texture_versions tracks sRGB and linear variants independently across uploadScene" {
    const allocator = std.testing.allocator;
    const MockCtx = struct {
        next_tex: u64 = 100,
        uploaded_color_spaces: std.ArrayList(render_3d.ColorSpace) = .empty,
        destroyed_textures: std.ArrayList(u64) = .empty,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.uploaded_color_spaces.deinit(alloc);
            self.destroyed_textures.deinit(alloc);
        }

        fn uploadMesh(_: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
            return 1;
        }
        fn destroyMesh(_: *anyopaque, _: u64) void {}
        fn uploadTexture(
            ctx_ptr: *anyopaque,
            _: *const render_3d.gltf.GltfTexture,
            _: ?*const render_3d.gltf.GltfImage,
            cs: render_3d.ColorSpace,
        ) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            try self.uploaded_color_spaces.append(std.testing.allocator, cs);
            const h = self.next_tex;
            self.next_tex += 1;
            return h;
        }
        fn destroyTexture(ctx_ptr: *anyopaque, gpu_h: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.destroyed_textures.append(std.testing.allocator, gpu_h) catch {};
        }
    };

    var mock: MockCtx = .{};
    defer mock.deinit(allocator);

    var asset_svc = assets.AssetService.init(allocator);
    defer asset_svc.deinit();
    var mat_reg = try pbr.MaterialRegistry.init(allocator);
    defer mat_reg.deinit();
    var bridge = render_3d.GltfRuntimeBridge.init(allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(.{
        .context = &mock,
        .upload_mesh = MockCtx.uploadMesh,
        .destroy_mesh = MockCtx.destroyMesh,
        .upload_texture = MockCtx.uploadTexture,
        .destroy_texture = MockCtx.destroyTexture,
    });

    var mem_src = assets.MemoryAssetSource.init(allocator);
    defer mem_src.deinit();
    const gltf_json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "images": [{ "uri": "data:image/png;base64,iVBORw0KGgo=" }],
        \\  "textures": [{ "source": 0 }],
        \\  "materials": [
        \\    {
        \\      "name": "SharedTexMat",
        \\      "pbrMetallicRoughness": {
        \\        "baseColorTexture": { "index": 0 }
        \\      },
        \\      "normalTexture": { "index": 0 }
        \\    }
        \\  ]
        \\}
    ;
    try mem_src.put("shared_tex_ver.gltf", gltf_json);
    try asset_svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&asset_svc, render_3d.MODULE_OWNER_ID);

    const scene_h = try asset_svc.load(render_3d.gltf.GltfScene, "memory://shared_tex_ver.gltf");
    try bridge.uploadScene(&asset_svc, &mat_reg, scene_h.raw);

    const mat_sub = asset_svc.getSubAsset(scene_h.raw, "Material0").?;
    const mat_handle = bridge.getMaterialHandle(mat_sub).?;
    const std_mat = mat_reg.getConst(mat_handle).?;
    const tex_sub = asset_svc.getSubAsset(scene_h.raw, "Texture0").?;

    const gpu_srgb_1 = bridge.getGpuTextureHandle(std_mat.base_color_tex).?;
    const gpu_lin_1 = bridge.getGpuTextureHandle(std_mat.normal_tex).?;
    try std.testing.expectEqual(@as(usize, 2), mock.uploaded_color_spaces.items.len);
    try std.testing.expectEqual(@as(?u32, 1), bridge.texture_versions.get(.{ .asset = tex_sub, .color_space = .srgb }));
    try std.testing.expectEqual(@as(?u32, 1), bridge.texture_versions.get(.{ .asset = tex_sub, .color_space = .linear }));

    // Bump asset version to 2 and update only the .srgb variant.
    try mem_src.put("shared_tex_ver.gltf", gltf_json);
    _ = try asset_svc.pollHotReload();
    try std.testing.expectEqual(@as(?u32, 2), asset_svc.getVersion(tex_sub));

    _ = try bridge.registerTexture(&asset_svc, tex_sub);
    try std.testing.expectEqual(@as(usize, 3), mock.uploaded_color_spaces.items.len);
    try std.testing.expectEqual(render_3d.ColorSpace.srgb, mock.uploaded_color_spaces.items[2]);
    try std.testing.expectEqual(@as(?u32, 2), bridge.texture_versions.get(.{ .asset = tex_sub, .color_space = .srgb }));
    try std.testing.expectEqual(@as(?u32, 1), bridge.texture_versions.get(.{ .asset = tex_sub, .color_space = .linear }));

    const gpu_srgb_2 = bridge.getGpuTextureHandle(std_mat.base_color_tex).?;
    try std.testing.expect(gpu_srgb_2 != gpu_srgb_1);
    try std.testing.expectEqual(gpu_lin_1, bridge.getGpuTextureHandle(std_mat.normal_tex).?);

    // Subsequent uploadScene() must still see .linear is at version 1 != 2 and update it.
    try bridge.uploadScene(&asset_svc, &mat_reg, scene_h.raw);
    try std.testing.expectEqual(@as(usize, 4), mock.uploaded_color_spaces.items.len);
    try std.testing.expectEqual(render_3d.ColorSpace.linear, mock.uploaded_color_spaces.items[3]);
    try std.testing.expectEqual(@as(?u32, 2), bridge.texture_versions.get(.{ .asset = tex_sub, .color_space = .linear }));
    try std.testing.expect(bridge.getGpuTextureHandle(std_mat.normal_tex).? != gpu_lin_1);
}

test "debug UAL1_Standard Idle_Loop joint matrices" {
    const glb_bytes = std.Io.Dir.cwd().readFileAlloc(std.testing.io, "examples/visual-animation/assets/UAL1_Standard.glb", std.testing.allocator, .limited(64 * 1024 * 1024)) catch return;
    defer std.testing.allocator.free(glb_bytes);

    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(@import("window").module());
    try app.registerModule(@import("graphics").module());
    try app.registerModule(assets.module());
    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.animation.module());
    try app.registerModule(render_3d.module());
    try app.initialize();

    const asset_svc = app.resources.get(assets.AssetService).?;
    const anim_svc = app.resources.get(render_3d.animation.AnimationService).?;
    var mem_src = assets.MemoryAssetSource.init(std.testing.allocator);
    defer mem_src.deinit();
    try asset_svc.registerSource(mem_src.descriptor("dbg.mem", "memory", 1000, 0));
    try mem_src.put("u.glb", glb_bytes);

    const sc_h = try asset_svc.load(render_3d.gltf.GltfScene, "memory://u.glb");
    var bridge = render_3d.GltfRuntimeBridge.init(std.testing.allocator);
    defer bridge.deinit();
    var inst = try render_3d.spawnGltfScene(std.testing.allocator, &app.world, asset_svc, &bridge, sc_h.raw, .{
        .animations = true,
        .animation_service = anim_svc,
    });
    defer inst.deinit(&app.world, null);

    if (inst.player_entity) |pe| {
        if (app.world.get(pe, render_3d.animation.AnimationPlayer)) |pl| {
            pl.play(inst.clips[9], .looping);
        }
    }
    try app.tick(0.016);

    for (inst.entities) |ent| {
        if (app.world.getConst(ent, scene.skin.SkinnedMesh)) |sm| {
            const jm = app.world.getConst(ent, scene.skin.JointMatrices).?;
            const j6 = sm.joints[6];
            const j6_gt = app.world.getConst(j6, scene.incremental.GlobalTransform3D).?.m;
            const j6_lt = app.world.getConst(j6, scene.incremental.LocalTransform3D).?;
            const j6_p = scene.graph.parentView(&app.world, j6);
            std.debug.print("Head j6_gt trans=({d:.3},{d:.3},{d:.3}) lt_trans=({d:.3},{d:.3},{d:.3}) has_parent={} jm6=({d:.3},{d:.3},{d:.3})\n", .{
                j6_gt[12],            j6_gt[13],            j6_gt[14],
                j6_lt.translation[0], j6_lt.translation[1], j6_lt.translation[2],
                j6_p != null,         jm.matrices[6][12],   jm.matrices[6][13],
                jm.matrices[6][14],
            });
            const j5 = sm.joints[5];
            const j5_gt = app.world.getConst(j5, scene.incremental.GlobalTransform3D).?.m;
            std.debug.print("Neck j5_gt trans=({d:.3},{d:.3},{d:.3})\n", .{ j5_gt[12], j5_gt[13], j5_gt[14] });
        }
    }
}

test "Render3D A07 culling contracts isolate multiple cameras, group bins, sort transparents, retain shadow casters, and respect fallback gates" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());

    // Two active primary-window cameras looking at disjoint regions of the world.
    const cam_a = try app.world.spawn();
    try app.world.set(cam_a, camera.Camera, .{ .order = 0 });
    try app.world.set(cam_a, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam_a, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 10 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    const cam_b = try app.world.spawn();
    try app.world.set(cam_b, camera.Camera, .{ .order = 1 });
    try app.world.set(cam_b, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam_b, camera.CameraPose, camera.CameraPose.lookAt(.{ 200, 0, 10 }, .{ 200, 0, 0 }, .{ 0, 1, 0 }));

    try app.initialize();
    const mat_reg = app.resources.get(pbr.MaterialRegistry).?;
    const opaque_mat = try mat_reg.add(.{ .alpha_mode = .opaque_ });
    const mask_mat = try mat_reg.add(.{ .alpha_mode = .mask, .alpha_cutoff = 0.5 });
    const blend_mat = try mat_reg.add(.{ .alpha_mode = .blend });

    // Two compatible opaque draws visible to cam_a -> 1 shared bin.
    const op1 = try app.world.spawn();
    try app.world.set(op1, render_3d.Transform3D, .{ .position = .{ -0.5, 0, 0 } });
    try app.world.set(op1, render_3d.MeshRef, .{ .mesh_asset = 100, .material_handle = opaque_mat, .bounds_radius = 1.0 });

    const op2 = try app.world.spawn();
    try app.world.set(op2, render_3d.Transform3D, .{ .position = .{ 0.5, 0, 0 } });
    try app.world.set(op2, render_3d.MeshRef, .{ .mesh_asset = 100, .material_handle = opaque_mat, .bounds_radius = 1.0 });

    // Alpha-mask draw visible to cam_a -> separate bin from opaque.
    const mask_e = try app.world.spawn();
    try app.world.set(mask_e, render_3d.Transform3D, .{ .position = .{ 0, 0, -1 } });
    try app.world.set(mask_e, render_3d.MeshRef, .{ .mesh_asset = 100, .material_handle = mask_mat, .bounds_radius = 1.0 });

    // Two transparent draws visible to cam_a at different distances -> excluded from bins, sorted back-to-front.
    const trans_near = try app.world.spawn();
    try app.world.set(trans_near, render_3d.Transform3D, .{ .position = .{ 0, 0, 4 } });
    try app.world.set(trans_near, render_3d.MeshRef, .{ .mesh_asset = 100, .material_handle = blend_mat, .bounds_radius = 1.0 });

    const trans_far = try app.world.spawn();
    try app.world.set(trans_far, render_3d.Transform3D, .{ .position = .{ 0, 0, -5 } });
    try app.world.set(trans_far, render_3d.MeshRef, .{ .mesh_asset = 100, .material_handle = blend_mat, .bounds_radius = 1.0 });

    // Opaque draw visible to cam_b only -> off-camera shadow caster for cam_a!
    const cam_b_mesh = try app.world.spawn();
    try app.world.set(cam_b_mesh, render_3d.Transform3D, .{ .position = .{ 200, 0, 0 } });
    try app.world.set(cam_b_mesh, render_3d.MeshRef, .{ .mesh_asset = 200, .material_handle = opaque_mat, .bounds_radius = 1.0 });

    const r3d = app.resources.get(render_3d.Render3DService).?;

    // 1. Default config (feature disabled) -> cpu_fallback with feature_disabled.
    try app.tick(1.0 / 60.0);
    const key_a: u64 = @bitCast(cam_a);
    const key_b: u64 = @bitCast(cam_b);
    const buf_a_default = r3d.cameraCullingBuffer(key_a).?;
    const buf_b_default = r3d.cameraCullingBuffer(key_b).?;
    try testing.expectEqual(render_3d.culling_contracts.CullingExecutionMode.cpu_fallback, buf_a_default.execution_mode);
    try testing.expectEqual(render_3d.culling_contracts.FallbackReason.feature_disabled, buf_a_default.fallback_reason);
    try testing.expectEqual(render_3d.culling_contracts.CullingExecutionMode.cpu_fallback, buf_b_default.execution_mode);

    // 2. Enable GPU culling with full adapter capabilities and re-tick.
    r3d.setCullingConfig(.{ .enabled = true });
    r3d.setCullingCapabilities(.{
        .compute_shaders = true,
        .indirect_draw = true,
        .indirect_first_instance = true,
        .max_storage_buffer_binding_size = 1024 * 1024,
    });
    try app.tick(1.0 / 60.0);

    const buf_a = r3d.cameraCullingBuffer(key_a).?;
    const buf_b = r3d.cameraCullingBuffer(key_b).?;

    // Execution mode upgraded to gpu_indirect_first_instance.
    try testing.expectEqual(render_3d.culling_contracts.CullingExecutionMode.gpu_indirect_first_instance, buf_a.execution_mode);
    try testing.expectEqual(render_3d.culling_contracts.FallbackReason.none, buf_a.fallback_reason);
    try testing.expectEqual(render_3d.culling_contracts.CullingExecutionMode.cpu_fallback, buf_a.effective_execution_mode);
    try testing.expectEqual(render_3d.culling_contracts.FallbackReason.recorder_uses_cpu_draws, buf_a.effective_fallback_reason);

    // Camera isolation: cam_a sees 3 opaque/mask binned draws (op1, op2, mask_e) and 2 transparent draws;
    // cam_b sees only cam_b_mesh (1 visible binned draw, 0 transparent).
    try testing.expectEqual(@as(usize, 3), buf_a.visible_draw_ids.items.len);
    try testing.expectEqual(@as(usize, 2), buf_a.transparent_draws.items.len);
    try testing.expectEqual(@as(usize, 1), buf_b.visible_draw_ids.items.len);
    try testing.expectEqual(@as(usize, 0), buf_b.transparent_draws.items.len);

    // Transparent draws for cam_a are strictly ordered back-to-front: trans_far (z=-5) before trans_near (z=4).
    try testing.expectEqual(@as(u64, @bitCast(trans_far)), buf_a.transparent_draws.items[0].stable_id.entity_key);
    try testing.expectEqual(@as(u64, @bitCast(trans_near)), buf_a.transparent_draws.items[1].stable_id.entity_key);

    // Off-camera shadow caster retention: cam_a retains cam_b_mesh as an off-camera shadow caster.
    try testing.expectEqual(@as(usize, 4), buf_a.shadow_casters.items.len);
    try testing.expectEqual(@as(usize, 1), buf_a.offCameraShadowCasterCount());
    // cam_b retains op1, op2, mask_e as off-camera shadow casters (3 off-camera + 1 on-camera = 4 total).
    try testing.expectEqual(@as(usize, 4), buf_b.shadow_casters.items.len);
    try testing.expectEqual(@as(usize, 3), buf_b.offCameraShadowCasterCount());

    // Batch grouping: op1+op2 share one bin (instance_count = 2), mask_e has its own bin (instance_count = 1),
    // and cam_b_mesh has its own bin (instance_count = 0 for cam_a, 1 for cam_b).
    try testing.expectEqual(@as(usize, 3), buf_a.bins.items.len);
    var found_merged_opaque_bin = false;
    for (buf_a.bins.items) |bin| {
        if (bin.batch_key.mesh_asset == 100 and bin.batch_key.alpha_mode == .opaque_) {
            try testing.expectEqual(@as(u32, 2), bin.candidate_count);
            try testing.expectEqual(@as(u32, 2), bin.indirect_args.instance_count);
            found_merged_opaque_bin = true;
        }
    }
    try testing.expect(found_merged_opaque_bin);
}

test "extraction builds a culling plan only when something consumes it" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    inline for (.{ window, graphics, scene, camera, render_3d }) |m| try app.registerModule(m.module());

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{});
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 10 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    // Two visible meshes and one behind the camera.
    for ([_]f32{ -1, 1, 50 }) |z| {
        const e = try app.world.spawn();
        try app.world.set(e, render_3d.Transform3D, .{ .position = .{ 0, 0, z } });
        try app.world.set(e, render_3d.MeshRef, .{ .mesh_asset = 1, .bounds_radius = 1.0 });
    }
    try app.initialize();
    const r3d = app.resources.get(render_3d.Render3DService).?;
    const key: u64 = @bitCast(cam);

    // Nobody reads the plan: draws and statistics are complete, the plan stays empty.
    try app.tick(1.0 / 60.0);
    const buffer = r3d.cameraCullingBuffer(key).?;
    try testing.expectEqual(@as(usize, 2), r3d.drawCount());
    try testing.expectEqual(@as(usize, 1), r3d.culled_count);
    try testing.expectEqual(@as(usize, 1), buffer.culled_camera_count);
    try testing.expectEqual(render_3d.culling_contracts.FallbackReason.feature_disabled, buffer.fallback_reason);
    try testing.expectEqual(@as(usize, 0), buffer.candidates.items.len);
    try testing.expectEqual(@as(usize, 0), buffer.shadow_casters.items.len);
    try testing.expectEqual(@as(usize, 0), buffer.bins.items.len);

    // A tool can ask for the CPU plan without enabling GPU culling.
    r3d.setCullingConfig(.{ .plan_when_disabled = true });
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(render_3d.culling_contracts.CullingExecutionMode.cpu_fallback, buffer.execution_mode);
    try testing.expectEqual(render_3d.culling_contracts.FallbackReason.feature_disabled, buffer.fallback_reason);
    try testing.expectEqual(@as(usize, 3), buffer.candidates.items.len);
    try testing.expectEqual(@as(usize, 3), buffer.shadow_casters.items.len);
    try testing.expectEqual(@as(usize, 1), buffer.offCameraShadowCasterCount());
    try testing.expectEqual(@as(usize, 2), buffer.cpu_fallback_draws.items.len);
    try testing.expectEqual(@as(usize, 1), buffer.culled_camera_count);

    // Dropping the request leaves no stale plan behind.
    r3d.setCullingConfig(.{});
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(usize, 0), buffer.candidates.items.len);
    try testing.expectEqual(@as(usize, 0), buffer.cpu_fallback_draws.items.len);
    try testing.expectEqual(@as(usize, 1), buffer.culled_camera_count);
    try testing.expectEqual(@as(usize, 2), r3d.drawCount());
}

test "glTF material conversion preserves normal and occlusion factors" {
    const material = render_3d.gltf.GltfMaterial{ .normal_scale = 0.35, .occlusion_strength = 0.65 };
    const converted = render_3d.GltfRuntimeBridge.toStandardMaterial(&material);
    try testing.expectApproxEqAbs(@as(f32, 0.35), converted.normal_scale, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.65), converted.ao_strength, 1e-6);
    try testing.expectEqual(@as(f32, 0), converted.transmission);
    try testing.expectEqual(@as(f32, 0), converted.thickness);
    try testing.expectEqual(@as(f32, 1), converted.specular_factor);
    try testing.expectEqual(@as(f32, 1), converted.uv_scale[0]);
}

test "glTF volume thickness copies onto StandardMaterial" {
    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "materials": [
        \\    { "extensions": { "KHR_materials_volume": { "thicknessFactor": 2.5 } } },
        \\    {}
        \\  ]
        \\}
    ;
    var imported = try render_3d.gltf.loadGltfSceneFromMemory(testing.allocator, json, null);
    defer imported.deinit();
    const thick = render_3d.GltfRuntimeBridge.toStandardMaterial(&imported.materials[0]);
    const plain = render_3d.GltfRuntimeBridge.toStandardMaterial(&imported.materials[1]);
    try testing.expectApproxEqAbs(@as(f32, 2.5), thick.thickness, 1e-6);
    try testing.expectEqual(@as(f32, 0), plain.thickness);
}

test "glTF loader binds transmission and anisotropy maps and keeps per-map transforms" {
    const allocator = testing.allocator;
    const MockCtx = struct {
        next_tex: u64 = 11,
        linear_uploads: usize = 0,

        fn uploadMesh(_: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
            return 1;
        }
        fn destroyMesh(_: *anyopaque, _: u64) void {}
        fn uploadTexture(
            ctx_ptr: *anyopaque,
            _: *const render_3d.gltf.GltfTexture,
            _: ?*const render_3d.gltf.GltfImage,
            cs: render_3d.ColorSpace,
        ) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            if (cs == .linear) self.linear_uploads += 1;
            const h = self.next_tex;
            self.next_tex += 1;
            return h;
        }
        fn destroyTexture(_: *anyopaque, _: u64) void {}
    };

    var mock: MockCtx = .{};
    var asset_svc = assets.AssetService.init(allocator);
    defer asset_svc.deinit();
    var mat_reg = try pbr.MaterialRegistry.init(allocator);
    defer mat_reg.deinit();
    var bridge = render_3d.GltfRuntimeBridge.init(allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(.{
        .context = &mock,
        .upload_mesh = MockCtx.uploadMesh,
        .destroy_mesh = MockCtx.destroyMesh,
        .upload_texture = MockCtx.uploadTexture,
        .destroy_texture = MockCtx.destroyTexture,
    });

    var mem_src = assets.MemoryAssetSource.init(allocator);
    defer mem_src.deinit();
    const gltf_json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "images": [
        \\    { "uri": "data:image/png;base64,iVBORw0KGgo=" },
        \\    { "uri": "data:image/png;base64,iVBORw0KGgo=" }
        \\  ],
        \\  "textures": [{ "source": 0 }, { "source": 1 }],
        \\  "materials": [
        \\    {
        \\      "name": "GlassAniso",
        \\      "pbrMetallicRoughness": {
        \\        "baseColorTexture": {
        \\          "index": 0,
        \\          "extensions": { "KHR_texture_transform": { "offset": [0.15, 0.25], "scale": [1.2, 1.4] } }
        \\        }
        \\      },
        \\      "extensions": {
        \\        "KHR_materials_transmission": {
        \\          "transmissionFactor": 0.6,
        \\          "transmissionTexture": {
        \\            "index": 0,
        \\            "extensions": { "KHR_texture_transform": { "offset": [0.35, 0.45], "scale": [0.5, 0.75], "rotation": 0.2 } }
        \\          }
        \\        },
        \\        "KHR_materials_anisotropy": {
        \\          "anisotropyStrength": 0.4,
        \\          "anisotropyRotation": 0.7,
        \\          "anisotropyTexture": {
        \\            "index": 1,
        \\            "texCoord": 1,
        \\            "extensions": { "KHR_texture_transform": { "offset": [0.55, 0.65], "rotation": 1.1 } }
        \\          }
        \\        }
        \\      }
        \\    },
        \\    { "name": "Plain" }
        \\  ]
        \\}
    ;
    try mem_src.put("glass_aniso.gltf", gltf_json);
    try asset_svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&asset_svc, render_3d.MODULE_OWNER_ID);

    const scene_h = try asset_svc.load(render_3d.gltf.GltfScene, "memory://glass_aniso.gltf");
    try bridge.uploadScene(&asset_svc, &mat_reg, scene_h.raw);

    const glass_sub = asset_svc.getSubAsset(scene_h.raw, "Material0").?;
    const glass = mat_reg.getConst(bridge.getMaterialHandle(glass_sub).?).?;
    try testing.expect(glass.transmission_tex != 0);
    try testing.expect(glass.anisotropy_tex != 0);
    try testing.expect(glass.transmission_tex != glass.anisotropy_tex);
    try testing.expect(bridge.getGpuTextureHandle(glass.transmission_tex) != null);
    try testing.expect(bridge.getGpuTextureHandle(glass.anisotropy_tex) != null);
    try testing.expect(mock.linear_uploads >= 2);
    try testing.expectApproxEqAbs(@as(f32, 0.6), glass.transmission, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.4), glass.anisotropy, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.7), glass.anisotropy_rotation, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.15), glass.uv_offset[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), glass.uv_offset[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.35), glass.transmission_uv.offset[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.45), glass.transmission_uv.offset[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), glass.transmission_uv.scale[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.75), glass.transmission_uv.scale[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.2), glass.transmission_uv.rotation, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.55), glass.anisotropy_uv.offset[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.65), glass.anisotropy_uv.offset[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.1), glass.anisotropy_uv.rotation, 1e-6);
    try testing.expectEqual(@as(u32, 1), glass.anisotropy_uv.tex_coord);

    const plain_sub = asset_svc.getSubAsset(scene_h.raw, "Material1").?;
    const plain = mat_reg.getConst(bridge.getMaterialHandle(plain_sub).?).?;
    try testing.expectEqual(@as(u64, 0), plain.transmission_tex);
    try testing.expectEqual(@as(u64, 0), plain.anisotropy_tex);
    try testing.expectEqual(@as(f32, 0), plain.anisotropy_rotation);
    try testing.expectEqual(@as(f32, 0), plain.transmission_uv.offset[0]);
    try testing.expectEqual(@as(f32, 1), plain.anisotropy_uv.scale[0]);
}

test "authored anisotropy rotation and a missing map keep the lit material contract" {
    const kept = render_3d.pbr.rotateAnisotropyFrame(.{ 1, 0, 0 }, .{ 0, 1, 0 }, 0);
    try testing.expectEqual([3]f32{ 1, 0, 0 }, kept.tangent);
    try testing.expectEqual([3]f32{ 0, 1, 0 }, kept.bitangent);
    const turned = render_3d.pbr.rotateAnisotropyFrame(.{ 1, 0, 0 }, .{ 0, 1, 0 }, std.math.pi / 2.0);
    try testing.expectApproxEqAbs(@as(f32, 0), turned.tangent[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), turned.tangent[1], 1e-5);
    const n = [3]f32{ 0, 0, 1 };
    const view = [3]f32{ 0, 0, 1 };
    const light = [3]f32{ 0.35, 0.1, 0.9 };
    const mesh = render_3d.pbr.anisotropicSpecular(n, kept.tangent, kept.bitangent, view, light, 0.35, 0.8);
    const rotated = render_3d.pbr.anisotropicSpecular(n, turned.tangent, turned.bitangent, view, light, 0.35, 0.8);
    try testing.expect(mesh != rotated);
    try testing.expectApproxEqAbs(@as(f32, 0.5), render_3d.pbr.transmissionFromMap(0.5, null), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.2), render_3d.pbr.transmissionFromMap(0.5, 0.4), 1e-6);
    const identity = render_3d.pbr.applyUvTransform(.{ 0.25, 0.5 }, .{});
    try testing.expectEqual([2]f32{ 0.25, 0.5 }, identity);
    const shifted = render_3d.pbr.applyUvTransform(.{ 0.25, 0.5 }, .{ .offset = .{ 0.1, 0.2 }, .scale = .{ 2, 1 } });
    try testing.expectApproxEqAbs(@as(f32, 0.6), shifted[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.7), shifted[1], 1e-6);
    const base_only = render_3d.pbr.StandardMaterial{ .uv_offset = .{ 0.3, 0.4 }, .metallic_roughness_uv = .{ .offset = .{ 0.8, 0.9 } } };
    try testing.expectApproxEqAbs(@as(f32, 0.3), render_3d.pbr.UvTransform.fromBase(base_only).offset[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.8), base_only.metallic_roughness_uv.offset[0], 1e-6);
}

test "extended material defaults keep the previous surface and decals stay local" {
    const mat = render_3d.pbr.StandardMaterial{};
    try testing.expectEqual(@as(f32, 0), mat.transmission);
    try testing.expectEqual(@as(f32, 0), mat.anisotropy);
    try testing.expectEqual(@as(f32, 1), mat.specular_factor);
    try testing.expectEqual(@as(f32, 0), mat.height_scale);
    try testing.expectEqual(@as(u64, 0), mat.specular_tex);
    try testing.expectEqual(@as(f32, 1), render_3d.pbr.lightTextureGain(0, 0.2));
    try testing.expectEqual(@as(f32, 0), render_3d.pbr.decalWeight(.{}, .{ 2, 0, 0 }));
    try testing.expect(render_3d.pbr.decalWeight(.{}, .{ 0, 0, 0 }) > 0);
    const base = [3]f32{ 0.2, 0.4, 0.6 };
    try testing.expectEqual(base, render_3d.pbr.applySurfaceExtension(base, mat, .{ 1, 1, 1 }));
    const n = [3]f32{ 0, 0, 1 };
    const tangent = [3]f32{ 1, 0, 0 };
    const bitangent = [3]f32{ 0, 1, 0 };
    const view = [3]f32{ 0, 0, 1 };
    const light = [3]f32{ 0.35, 0.1, 0.9 };
    const iso = render_3d.pbr.anisotropicSpecular(n, tangent, bitangent, view, light, 0.35, 0);
    const turned = render_3d.pbr.anisotropicSpecular(n, bitangent, .{ -1, 0, 0 }, view, light, 0.35, 0.8);
    const aligned = render_3d.pbr.anisotropicSpecular(n, tangent, bitangent, view, light, 0.35, 0.8);
    try testing.expect(aligned != turned);
    const brightness_only = iso * (1.0 - 0.15 * 0.8);
    try testing.expect(@abs(aligned - brightness_only) > 1e-4);
    const low_ior = render_3d.pbr.transmissionUv(.{ 0.5, 0.5 }, n, tangent, bitangent, .{ 0.2, 0.0, 0.98 }, 1.1);
    const high_ior = render_3d.pbr.transmissionUv(.{ 0.5, 0.5 }, n, tangent, bitangent, .{ 0.2, 0.0, 0.98 }, 1.8);
    try testing.expect(low_ior[0] != high_ior[0] or low_ior[1] != high_ior[1]);
    const flat = render_3d.pbr.transmissionUv(.{ 0.5, 0.5 }, n, tangent, bitangent, view, 1.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), flat[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), flat[1], 1e-5);
    try testing.expectEqual([2]f32{ 0.25, 0.5 }, render_3d.pbr.parallaxUv(.{ 0.25, 0.5 }, 0.9, 0, .{ 1, 0 }));
    const grazing = render_3d.pbr.parallaxUvSteps(.{ 0.25, 0.5 }, 0.9, 0.2, .{ 0.9, 0.1 }, 8);
    const limited = render_3d.pbr.parallaxUvSteps(.{ 0.25, 0.5 }, 0.9, 0.2, .{ 0.9, 0.1 }, 1);
    try testing.expect(grazing[0] != limited[0]);
    // Height 0.9 is above 0.5, so the UV moves against the view.
    // Target coverage is 0.4, so eight steps take four layers and one step takes one full layer.
    try testing.expect(grazing[0] < 0.25);
    try testing.expect(grazing[1] < 0.5);
    try testing.expect(limited[0] < grazing[0]);
    try testing.expectApproxEqAbs(@as(f32, 0.25 - 4.0 * 0.9 * 0.2 / 8.0), grazing[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5 - 4.0 * 0.1 * 0.2 / 8.0), grazing[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.25 - 0.9 * 0.2), limited[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.25 - grazing[0]), 0.09, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.25 - limited[0]), 0.18, 1e-5);
    const flat_shift = render_3d.pbr.parallaxUvSteps(.{ 0.25, 0.5 }, 0.1, 0.2, .{ 0.9, 0.1 }, 8);
    try testing.expect(flat_shift[0] > 0.25);
    try testing.expect(flat_shift[1] > 0.5);
    try testing.expectEqual(@as(f32, 0), render_3d.pbr.decalWeightOnLayers(.{ .layers = 0b0010 }, .{ 0, 0, 0 }, 0b0001));
    try testing.expect(render_3d.pbr.decalWeightOnLayers(.{ .layers = 0b0010 }, .{ 0, 0, 0 }, 0b0010) > 0);
    const untinted = render_3d.pbr.applySurfaceExtension(.{ 1, 1, 1 }, .{ .specular_color = .{ 1, 0.2, 0.2 } }, .{ 1, 1, 1 });
    try testing.expectEqual([3]f32{ 1, 1, 1 }, untinted);
    const lobe = render_3d.pbr.scaleDielectricSpecular(.{ 0.5, 0.5, 0.5 }, .{ .specular_color = .{ 1, 0.2, 0.2 } }, 1);
    try testing.expect(lobe[1] < lobe[0]);
    try testing.expectEqual([3]f32{ 0.04, 0.04, 0.04 }, render_3d.pbr.scaleDielectricSpecular(.{ 0.04, 0.04, 0.04 }, .{}, 1));
    const mapped_lobe = render_3d.pbr.scaleDielectricSpecular(.{ 0.5, 0.4, 0.3 }, .{ .specular_tex = 1 }, 0);
    try testing.expectEqual([3]f32{ 0, 0, 0 }, mapped_lobe);
    const kept_lobe = render_3d.pbr.scaleDielectricSpecular(.{ 0.5, 0.4, 0.3 }, .{ .specular_tex = 1 }, 1);
    try testing.expectEqual([3]f32{ 0.5, 0.4, 0.3 }, kept_lobe);
    const thick = render_3d.pbr.applySurfaceExtension(.{ 1, 1, 1 }, .{ .transmission = 1, .thickness = 2, .base_color = .{ 0.2, 0.8, 0.2, 1 } }, .{ 1, 1, 1 });
    try testing.expect(thick[1] > thick[0]);
    try testing.expectEqual([4]f32{ 0.2, 0.4, 0.6, 1 }, render_3d.pbr.applyDecal(.{ 0.2, 0.4, 0.6, 1 }, .{}, .{ 2, 0, 0 }));
    try testing.expectEqual([4]f32{ 0, 0, 0, 0 }, render_3d.pbr.litFeatureFlags(mat, 0, 0));
    var mapped = mat;
    mapped.specular_tex = 4;
    mapped.height_tex = 5;
    mapped.height_scale = 0.2;
    try testing.expectEqual([4]f32{ 1, 1, 1, 1 }, render_3d.pbr.litFeatureFlags(mapped, 8, 9));
    try testing.expectEqual(@as(u32, 4), render_3d.pbr.featurePointSlot(1));
    try testing.expectEqual(@as(u32, 260), render_3d.pbr.featureSpotSlot(1));
    try testing.expectEqual(@as(u32, 516), render_3d.pbr.featureRectSlot(1));
    try testing.expect(render_3d.pbr.featureMapSampleable(false, false));
    try testing.expect(!render_3d.pbr.featureMapSampleable(true, false));
    const grid = render_3d.pbr.featureAtlasGrid(4, 32, 8192);
    try testing.expectEqual(@as(u32, 32), grid.tile);
    try testing.expect(grid.width >= 66 and grid.height >= 66);
    const shrunk = render_3d.pbr.featureAtlasGrid(4, 4096, 64);
    try testing.expect(shrunk.width <= 64 and shrunk.height <= 64);
}

test "decal projection uses the receiving face and transmission capture maps past the screen" {
    const decal = render_3d.pbr.Decal{ .center = .{ 0, 0, 0 }, .half_extents = .{ 1, 1, 1 } };
    const front = render_3d.pbr.decalProjectUv(decal, .{ -0.5, 0.25, 1 }, .{ 0, 0, 1 });
    try testing.expectApproxEqAbs(@as(f32, 0.25), front[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.625), front[1], 1e-5);
    const side = render_3d.pbr.decalProjectUv(decal, .{ 1, -0.5, 0.25 }, .{ 1, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.25), side[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.625), side[1], 1e-5);
    const other_side = render_3d.pbr.decalProjectUv(decal, .{ 1, 0.5, -0.25 }, .{ 1, 0, 0 });
    try testing.expect(side[0] != other_side[0] or side[1] != other_side[1]);
    const top = render_3d.pbr.decalProjectUv(decal, .{ -0.5, 1, 0.25 }, .{ 0, 1, 0 });
    try testing.expectApproxEqAbs(@as(f32, 0.25), top[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.625), top[1], 1e-5);
    try testing.expectEqual(@as(u32, 2), render_3d.pbr.transmission_capture_expand);
    const center = render_3d.pbr.transmissionCaptureUv(.{ 0.5, 0.5 }, 2);
    try testing.expectApproxEqAbs(@as(f32, 0.5), center[0], 1e-5);
    const left = render_3d.pbr.transmissionCaptureUv(.{ 0, 0.5 }, 2);
    try testing.expectApproxEqAbs(@as(f32, 0.25), left[0], 1e-5);
    const past = render_3d.pbr.transmissionCaptureUv(.{ -0.2, 0.5 }, 2);
    try testing.expect(past[0] > 0.05 and past[0] < 0.25);
}

test "lit material resolution maps specular and height texture ids" {
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.gpu_texture_handles.put(testing.allocator, 7, 70);
    try bridge.gpu_texture_handles.put(testing.allocator, 8, 80);
    try bridge.gpu_texture_handles.put(testing.allocator, 9, 90);
    try bridge.gpu_texture_handles.put(testing.allocator, 10, 100);
    const resolved = render_3d.resolveMaterialTextures(.{
        .specular_tex = 7,
        .height_tex = 8,
        .height_scale = 0.1,
        .transmission_tex = 9,
        .anisotropy_tex = 10,
        .anisotropy_rotation = 0.7,
        .transmission_uv = .{ .offset = .{ 0.2, 0.3 } },
    }, &bridge);
    try testing.expectEqual(@as(u64, 70), resolved.specular_tex);
    try testing.expectEqual(@as(u64, 80), resolved.height_tex);
    try testing.expectEqual(@as(u64, 90), resolved.transmission_tex);
    try testing.expectEqual(@as(u64, 100), resolved.anisotropy_tex);
    try testing.expectApproxEqAbs(@as(f32, 0.7), resolved.anisotropy_rotation, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.2), resolved.transmission_uv.offset[0], 1e-6);
    const unchanged = render_3d.resolveMaterialTextures(.{}, &bridge);
    try testing.expectEqual(@as(u64, 0), unchanged.specular_tex);
    try testing.expectEqual(@as(u64, 0), unchanged.height_tex);
    try testing.expectEqual(@as(u64, 0), unchanged.transmission_tex);
    try testing.expectEqual(@as(u64, 0), unchanged.anisotropy_tex);
}

test "mesh LOD history keeps free slots under LOD entity churn" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{});
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    try app.initialize();
    defer app.shutdown();

    var lod = render_3d.MeshLod{ .level_count = 1 };
    lod.levels[0] = .{ .mesh_asset = 2, .switch_distance = 50 };
    // Short-lived LOD meshes (e.g. streamed props) are replaced every frame; recycled entity indices get a new
    // generation, so the history never sees a removed key again.
    var live: [16]engine.EntityHandle = undefined;
    for (&live) |*entity| entity.* = try app.world.spawn();
    for (0..3_000) |_| {
        for (&live) |*entity| {
            _ = try app.world.despawn(entity.*);
            entity.* = try app.world.spawn();
            try app.world.set(entity.*, render_3d.Transform3D, .{ .position = .{ 0, 0, 0 } });
            try app.world.set(entity.*, render_3d.MeshRef, .{ .mesh_asset = 1, .bounds_radius = 1.0 });
            try app.world.set(entity.*, render_3d.MeshLod, lod);
        }
        try app.tick(1.0 / 60.0);
    }
    const r3d = app.resources.get(render_3d.Render3DService).?;
    // Tombstones must not take over the free slots, or every lookup of a new LOD entity probes the whole table.
    const map = &r3d.lod_history;
    var free: usize = 0;
    for (map.metadata.?[0..map.capacity()]) |slot| {
        if (slot.isFree()) free += 1;
    }
    try testing.expect(free * 4 >= map.capacity() - map.count());
}

// Moved from render_3d.zig, where it was never compiled: extraction needs the window and graphics modules.
test "extract3DSystem preserves and forwards ShadowCasterDraw material and skinning state" {
    const ShadowTestMat = struct {
        tint: [4]f32 = .{ 1, 0.5, 0.25, 1 },
    };

    const MockCapture = struct {
        shadow_calls: usize = 0,
        layers: u32 = 0,
        joint_count: usize = 0,
        mat_type_id: u64 = 0,
        spec_key_hash: u64 = 0,
        has_uniforms: bool = false,
        vs_wgsl: ?[]const u8 = null,
        fs_wgsl: ?[]const u8 = null,
        entry_vs: []const u8 = "",
        entry_fs: []const u8 = "",
        pass_kind: ?render_3d.materials.PassKind = null,
        pass_vs: ?[]const u8 = null,
        pass_fs: ?[]const u8 = null,
        binding_count: usize = 0,

        fn beginPbrFrame(_: *anyopaque, _: *const render_3d.pbr.ExtractedPbrFrame) anyerror!void {}
        fn submitLitMesh(_: *anyopaque, _: u64, _: u64, _: [16]f32, _: [16]f32, _: render_3d.pbr.StandardMaterial, _: [4]f32) anyerror!void {}
        fn endPbrFrame(_: *anyopaque) anyerror!void {}

        fn setDrawLayers(ctx: *anyopaque, layers: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.layers = layers;
        }
        fn setJointMatrices(ctx: *anyopaque, jm: []const [16]f32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.joint_count = jm.len;
        }
        fn setCustomMaterial(
            ctx: *anyopaque,
            _: ?render_3d.pbr.MaterialHandle,
            type_id: u64,
            spec_key_hash: u64,
            _: render_3d.materials.MaterialPipelineState,
            uniforms: ?[]const u8,
            vs_wgsl: ?[]const u8,
            fs_wgsl: ?[]const u8,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mat_type_id = type_id;
            self.spec_key_hash = spec_key_hash;
            self.has_uniforms = uniforms != null;
            self.vs_wgsl = vs_wgsl;
            self.fs_wgsl = fs_wgsl;
        }
        fn setCustomShaderEntries(ctx: *anyopaque, vs_entry: []const u8, fs_entry: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entry_vs = vs_entry;
            self.entry_fs = fs_entry;
        }
        fn setCustomPassShaders(
            ctx: *anyopaque,
            pass: render_3d.materials.PassKind,
            _: []const u8,
            _: []const u8,
            vs_wgsl: ?[]const u8,
            fs_wgsl: ?[]const u8,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.pass_kind = pass;
            self.pass_vs = vs_wgsl;
            self.pass_fs = fs_wgsl;
        }
        fn setCustomBindings(ctx: *anyopaque, bindings: []const render_3d.materials.BindingDesc, _: []const render_3d.materials.CustomResourceBinding) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.binding_count = bindings.len;
        }
        fn submitShadowCaster(ctx: *anyopaque, _: u64, _: [16]f32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.shadow_calls += 1;
        }
    };

    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());
    try app.initialize();

    const svc = app.resources.get(render_3d.Render3DService).?;
    const mat_reg = app.resources.get(render_3d.pbr.MaterialRegistry).?;

    try mat_reg.registerType(ShadowTestMat, .{
        .name = "shadow_test_mat",
        .shaders = .{
            .vertex = .{ .id = 101 },
            .fragment = .{ .id = 102 },
            .shadow_vertex = .{ .id = 103 },
            .shadow_fragment = .{ .id = 104 },
            .shadow_vertex_entry = "shadow_vs",
            .shadow_fragment_entry = "shadow_fs",
        },
        .compiled_vs_wgsl = "fwd_vs_src",
        .compiled_fs_wgsl = "fwd_fs_src",
        .compiled_shadow_vs_wgsl = "shadow_vs_src",
        .compiled_shadow_fs_wgsl = "shadow_fs_src",
        .bindings = &.{.{ .group = 3, .binding = 1, .kind = .uniform_buffer, .min_size = 16 }},
        .uniform_layout = .{
            .total_size = 16,
            .fields = &.{.{ .field_name = "tint", .offset = 0, .kind = .vec4f }},
        },
    });
    const mh = try mat_reg.addTyped(ShadowTestMat, .{});

    var capture = MockCapture{};
    svc.setPbrBackend(.{
        .ctx = &capture,
        .beginPbrFrame = MockCapture.beginPbrFrame,
        .submitLitMesh = MockCapture.submitLitMesh,
        .submitShadowCaster = MockCapture.submitShadowCaster,
        .setDrawLayers = MockCapture.setDrawLayers,
        .setJointMatrices = MockCapture.setJointMatrices,
        .setCustomMaterial = MockCapture.setCustomMaterial,
        .setCustomShaderEntries = MockCapture.setCustomShaderEntries,
        .setCustomPassShaders = MockCapture.setCustomPassShaders,
        .setCustomBindings = MockCapture.setCustomBindings,
        .endPbrFrame = MockCapture.endPbrFrame,
    });

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{ .order = 0 });
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    // Place mesh behind camera so it is frustum-culled and routed into shadow_casters.
    const caster = try app.world.spawn();
    try app.world.set(caster, render_3d.Transform3D, .{ .position = .{ 0, 0, 50 } });
    try app.world.set(caster, render_3d.MeshRef, .{
        .mesh_asset = 42,
        .material_handle = mh,
        .bounds_radius = 0.5,
        .bounds_override = true,
    });
    try app.world.set(caster, render_3d.pbr.RenderLayers, .{ .mask = 0b101 });
    var jm = try scene.skin.JointMatrices.init(testing.allocator, 2);
    var jm_owned = true;
    errdefer if (jm_owned) jm.deinit();
    try app.world.set(caster, scene.skin.JointMatrices, jm);
    jm_owned = false;

    try app.tick(1.0 / 60.0);

    try std.testing.expectEqual(@as(usize, 0), svc.extracted_draws.items.len);
    try std.testing.expectEqual(@as(usize, 1), svc.shadow_casters.items.len);
    const sc = svc.shadow_casters.items[0];
    try std.testing.expectEqualStrings("fwd_vs_src", sc.custom_vs_wgsl.?);
    try std.testing.expectEqualStrings("fwd_fs_src", sc.custom_fs_wgsl.?);
    try std.testing.expectEqualStrings("shadow_vs_src", sc.custom_shadow_vs_wgsl.?);
    try std.testing.expectEqualStrings("shadow_fs_src", sc.custom_shadow_fs_wgsl.?);
    try std.testing.expectEqual(@as(usize, 2), sc.joint_matrices.?.len);
    try std.testing.expectEqual(@as(u32, 0b101), sc.layers);

    try std.testing.expectEqual(@as(usize, 1), capture.shadow_calls);
    try std.testing.expectEqual(@as(u32, 0b101), capture.layers);
    try std.testing.expectEqual(@as(usize, 2), capture.joint_count);
    try std.testing.expect(capture.mat_type_id != 0);
    try std.testing.expect(capture.spec_key_hash != 0);
    try std.testing.expect(capture.has_uniforms);
    try std.testing.expectEqualStrings("fwd_vs_src", capture.vs_wgsl.?);
    try std.testing.expectEqualStrings("fwd_fs_src", capture.fs_wgsl.?);
    try std.testing.expectEqualStrings("shadow_vs", capture.entry_vs);
    try std.testing.expectEqualStrings("shadow_fs", capture.entry_fs);
    try std.testing.expectEqual(render_3d.materials.PassKind.shadow_pass, capture.pass_kind.?);
    try std.testing.expectEqualStrings("shadow_vs_src", capture.pass_vs.?);
    try std.testing.expectEqualStrings("shadow_fs_src", capture.pass_fs.?);
    try std.testing.expectEqual(@as(usize, 1), capture.binding_count);
}

test "skinned mesh whose joints move it into view is not frustum-culled by its bind-pose bounds" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{ .order = 0 });
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    // Mesh node behind the camera; its single joint carries every vertex 50 units forward, to the origin.
    const skinned = try app.world.spawn();
    try app.world.set(skinned, render_3d.Transform3D, .{ .position = .{ 0, 0, 50 } });
    try app.world.set(skinned, render_3d.MeshRef, .{ .mesh_asset = 42, .bounds_radius = 0.5, .bounds_override = true });
    var jm = try scene.skin.JointMatrices.init(testing.allocator, 1);
    jm.matrices[0][14] = -50.0;
    try app.world.set(skinned, scene.skin.JointMatrices, jm);

    try app.initialize();
    try app.tick(1.0 / 60.0);
    const r3d = app.resources.get(render_3d.Render3DService).?;
    try testing.expectEqual(@as(usize, 1), r3d.drawCount());
}

test "a LOD mesh with a non-finite transform does not stop the frame's extraction" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{});
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    try app.initialize();
    defer app.shutdown();

    var lod = render_3d.MeshLod{ .level_count = 1 };
    lod.levels[0] = .{ .mesh_asset = 2, .switch_distance = 50 };
    // A LOD mesh whose transform went non-finite (e.g. a physics blow-up) next to an ordinary mesh.
    const broken = try app.world.spawn();
    try app.world.set(broken, render_3d.Transform3D, .{ .position = .{ std.math.nan(f32), 0, 0 } });
    try app.world.set(broken, render_3d.MeshRef, .{ .mesh_asset = 1, .bounds_radius = 1.0 });
    try app.world.set(broken, render_3d.MeshLod, lod);
    const fine = try app.world.spawn();
    try app.world.set(fine, render_3d.Transform3D, .{ .position = .{ 0, 0, 0 } });
    try app.world.set(fine, render_3d.MeshRef, .{ .mesh_asset = 1, .bounds_radius = 1.0 });

    try app.tick(1.0 / 60.0);
    const r3d = app.resources.get(render_3d.Render3DService).?;
    var found = false;
    for (r3d.extracted_draws.items) |draw| {
        if (draw.entity.index == fine.index and draw.entity.generation == fine.generation) found = true;
    }
    try testing.expect(found);
}

test "instance bytes differ for a static scene, a partly moving scene, and a fully dynamic scene" {
    const stride = @sizeOf([4]f32);
    var previous: [stride * 3]u8 = @splat(3);
    const static_plan = try render_3d.instance_upload.plan(testing.allocator, &previous, &previous, stride);
    defer testing.allocator.free(static_plan.spans);
    var partial = previous;
    partial[stride] = 8;
    const partial_plan = try render_3d.instance_upload.plan(testing.allocator, &previous, &partial, stride);
    defer testing.allocator.free(partial_plan.spans);
    var dynamic: [stride * 3]u8 = @splat(9);
    const dynamic_plan = try render_3d.instance_upload.plan(testing.allocator, &previous, &dynamic, stride);
    defer testing.allocator.free(dynamic_plan.spans);
    try testing.expectEqual(@as(u64, 0), static_plan.bytes);
    try testing.expectEqual(@as(u64, stride), partial_plan.bytes);
    try testing.expectEqual(@as(u64, dynamic.len), dynamic_plan.bytes);
}

test "CPU clusters accept 64, 512, and 4096 lights and an orthographic camera" {
    const identity = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const near: f32 = 0.1;
    const far: f32 = 100.0;
    const persp = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, far / (near - far), -1, 0, 0, near * far / (near - far), 0 };
    // Orthographic [0, 1] depth. depthProjection must recover a finite range.
    const ortho = [16]f32{ 0.2, 0, 0, 0, 0, 0.2, 0, 0, 0, 0, 1.0 / (near - far), 0, 0, 0, near / (near - far), 1 };
    const ortho_range = render_3d.cluster.depthProjection(ortho).?;
    try testing.expect(ortho_range.orthographic);
    for ([_]usize{ 64, 512, 4096 }) |count| {
        const lights = try testing.allocator.alloc(render_3d.pbr.ExtractedPointLight, count);
        defer testing.allocator.free(lights);
        for (lights, 0..) |*light, i| {
            light.* = .{
                .position = .{ @as(f32, @floatFromInt(i % 16)) * 0.2 - 1.5, 0, -4 },
                .color = .{ 1, 1, 1 },
                .intensity_lumens = 40,
                .range = 1.5,
                .radius = 0.05,
                .shadows_enabled = false,
            };
        }
        var scratch: render_3d.cluster.ClusterScratch = .{};
        defer scratch.deinit(testing.allocator);
        const view = try render_3d.cluster.buildClustersInto(&scratch, testing.allocator, identity, persp, near, far, lights, &.{}, &.{});
        try testing.expectEqual(render_3d.cluster.CLUSTER_COUNT, view.entries.len);
        const ortho_view = try render_3d.cluster.buildClustersInto(&scratch, testing.allocator, identity, ortho, ortho_range.near, ortho_range.far, lights, &.{}, &.{});
        try testing.expectEqual(render_3d.cluster.CLUSTER_COUNT, ortho_view.entries.len);
    }
}

test "device loss during a pending upload and readback reloads the asset package, recreates views, and keeps simulation" {
    const glb_bytes = try buildTestCharacterGlb(testing.allocator);
    defer testing.allocator.free(glb_bytes);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/character.glb", glb_bytes);
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);

    const MockGpu = struct {
        next_mesh: u64 = 40,
        next_tex: u64 = 80,
        destroyed_meshes: usize = 0,
        destroyed_textures: usize = 0,
        fn uploadMesh(ctx: *anyopaque, _: *const render_3d.gltf.MeshData) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const id = self.next_mesh;
            self.next_mesh += 1;
            return id;
        }
        fn destroyMesh(ctx: *anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed_meshes += 1;
        }
        fn uploadTexture(ctx: *anyopaque, _: *const render_3d.gltf.GltfTexture, img: ?*const render_3d.gltf.GltfImage, _: render_3d.ColorSpace) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try testing.expect(img != null);
            const id = self.next_tex;
            self.next_tex += 1;
            return id;
        }
        fn destroyTexture(ctx: *anyopaque, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed_textures += 1;
        }
        fn hooks(self: *@This()) render_3d.GpuResourceHooks {
            return .{
                .context = self,
                .upload_mesh = uploadMesh,
                .destroy_mesh = destroyMesh,
                .upload_texture = uploadTexture,
                .destroy_texture = destroyTexture,
            };
        }
    };

    var gpu_be = MockGpu{};
    var mat_reg = try pbr.MaterialRegistry.init(testing.allocator);
    defer mat_reg.deinit();
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(gpu_be.hooks());

    const loaded_scene = try svc.load(render_3d.gltf.GltfScene, "memory://models/character.glb");
    const mesh_sub = svc.getSubAsset(loaded_scene.raw, "Mesh0/Primitive0").?;
    try bridge.uploadScene(&svc, &mat_reg, loaded_scene.raw);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(loaded_scene.raw).?);
    const first_gpu = bridge.getGpuMeshHandle(bridge.getMeshId(mesh_sub).?).?;

    const LossDevice = struct {
        next: u32 = 1,
        cancelled: bool = false,
        lost: bool = false,
        fn device(self: *@This()) graphics.gpu.GpuDevice {
            return .{ .ctx = self, .vtable = &vtable };
        }
        fn lose(self: *@This()) void {
            self.lost = true;
        }
        const vtable: graphics.gpu.GpuDevice.VTable = blk: {
            var v: graphics.gpu.GpuDevice.VTable = undefined;
            v.create_buffer = createBuffer;
            v.destroy_buffer = destroyBuffer;
            v.write_buffer = writeBuffer;
            v.begin_readback = beginReadback;
            v.poll_readback = pollReadback;
            v.cancel_readback = cancelReadback;
            v.poll = poll;
            break :blk v;
        };
        fn handle(ctx: *anyopaque, comptime H: type) H {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer self.next += 1;
            return .{ .index = self.next, .generation = 1 };
        }
        fn createBuffer(ctx: *anyopaque, _: graphics.gpu.BufferDesc) anyerror!graphics.gpu.BufferHandle {
            return handle(ctx, graphics.gpu.BufferHandle);
        }
        fn destroyBuffer(_: *anyopaque, _: graphics.gpu.BufferHandle) void {}
        fn writeBuffer(_: *anyopaque, _: graphics.gpu.BufferHandle, _: u64, _: []const u8) anyerror!void {}
        fn beginReadback(ctx: *anyopaque, _: graphics.gpu.BufferHandle, _: u64, _: u64) anyerror!graphics.gpu.ReadbackHandle {
            return handle(ctx, graphics.gpu.ReadbackHandle);
        }
        fn pollReadback(ctx: *anyopaque, _: graphics.gpu.ReadbackHandle, _: []u8) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.lost) return error.GpuFailure;
            return false;
        }
        fn cancelReadback(ctx: *anyopaque, _: graphics.gpu.ReadbackHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancelled = true;
        }
        fn poll(_: *anyopaque, _: bool) void {}
    };

    var loss = LossDevice{};
    const device = loss.device();
    const uploaded = try device.createBuffer(.{ .size = 16, .usage = .{ .copy_dst = true } });
    const uploaded_bytes = [_]u8{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 };
    try device.writeBuffer(uploaded, 0, &uploaded_bytes);
    const readback = try device.beginReadback(uploaded, 0, 16);
    var pending: [16]u8 = undefined;
    try testing.expect(!try device.pollReadback(readback, &pending));

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const entity = try app.world.spawn();
    try app.initialize();
    try app.tick(1.0 / 60.0);
    const before = app.world.entity_count;

    var service = prism.PrismService.init(testing.allocator);
    defer service.deinit();
    const lost_view = try service.views.createDefaultView(64, 64);

    loss.lose();
    try testing.expect(loss.lost);
    try testing.expectError(error.GpuFailure, device.pollReadback(readback, &pending));
    device.cancelReadback(readback);
    try testing.expect(loss.cancelled);

    try bridge.recoverAfterDeviceLoss(&svc, &mat_reg, loaded_scene.raw);
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(loaded_scene.raw).?);
    const reloaded_gpu = bridge.getGpuMeshHandle(bridge.getMeshId(mesh_sub).?).?;
    try testing.expect(reloaded_gpu != first_gpu);
    try testing.expect(svc.getTyped(render_3d.gltf.GltfScene, loaded_scene.raw) != null);
    try testing.expect(gpu_be.destroyed_meshes > 0);

    try testing.expect(service.destroyView(lost_view));
    const restored = try service.views.createDefaultView(80, 48);
    try testing.expect(service.destroyView(restored));

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(before, app.world.entity_count);
    try testing.expect(app.world.isAlive(entity));
}
