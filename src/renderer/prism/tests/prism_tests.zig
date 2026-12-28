//! Prism Stage 01 Foundation Tests (`src/renderer/prism/tests/prism_tests.zig`).

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const graphics = @import("graphics");
const prism = @import("prism");

test "ViewRegistry generational handles, resize invalidation, and capability fallback" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(prism.module());
    try app.initialize();

    const svc = app.resources.get(prism.PrismService).?;
    const v1 = try svc.views.createView(1280, 720, .{
        .lighting = .ray_traced,
        .anti_aliasing = .taa,
        .resolution_scale = 1.0,
        .allow_fallback = true,
    });
    try testing.expect(v1.isValid());
    try testing.expectEqual(@as(usize, 1), svc.views.activeCount());

    // Default headless capabilities have no RT/hybrid/TAA -> graceful fallback
    const eff = try svc.resolveView(v1);
    try testing.expectEqual(prism.LightingMode.rasterized, eff.lighting);
    try testing.expectEqual(prism.AntiAliasingMode.fxaa, eff.anti_aliasing);
    try testing.expect(eff.fallback_reason != .none);

    // Strict mode rejects unsupported features
    const strict_v = try svc.views.createView(800, 600, .{
        .lighting = .ray_traced,
        .allow_fallback = false,
    });
    try testing.expectError(error.UnsupportedRenderFeature, svc.resolveView(strict_v));

    // Resize invalidates temporal history
    svc.views.getView(v1).?.history_valid = true;
    try testing.expect(svc.views.resizeView(v1, 1920, 1080));
    try testing.expect(!svc.views.getView(v1).?.history_valid);

    // Destroy invalidates old handle and bumps generation on reuse
    try testing.expect(svc.views.destroyView(v1));
    try testing.expect(svc.views.getView(v1) == null);
    const v1_reused = try svc.views.createView(640, 480, .{});
    try testing.expectEqual(v1.index, v1_reused.index);
    try testing.expect(v1_reused.generation != v1.generation);
}

test "ViewRegistry creates default views with configured settings" {
    var views = prism.ViewRegistry.init(testing.allocator);
    defer views.deinit();
    views.default_settings = .{ .anti_aliasing = .taa, .resolution_scale = 0.75, .allow_fallback = false };

    const id = try views.createDefaultView(1920, 1080);
    const view = views.getView(id).?;
    try testing.expectEqual(prism.AntiAliasingMode.taa, view.settings.anti_aliasing);
    try testing.expectEqual(@as(f32, 0.75), view.settings.resolution_scale);
    try testing.expect(!view.settings.allow_fallback);
}

test "Forward+ graph orders dynamic GI before opaque lighting when enabled" {
    var graph = try prism.buildDefaultForwardPlusGraph(testing.allocator, .{
        .enable_shadows = false,
        .enable_local_shadows = false,
        .enable_dynamic_gi = true,
        .enable_ssao = false,
        .enable_screen_transport = false,
        .enable_volumetric = false,
        .enable_auto_exposure = false,
        .enable_bloom = false,
    });
    defer graph.deinit();

    var schedule = try graph.compile(testing.allocator);
    defer schedule.deinit();

    var gi_position: ?usize = null;
    var opaque_position: ?usize = null;
    for (schedule.order, 0..) |pass_index, order_index| {
        switch (graph.passes.items[pass_index].kind) {
            .dynamic_gi => gi_position = order_index,
            .opaque_lighting => opaque_position = order_index,
            else => {},
        }
    }
    try testing.expect(gi_position != null);
    try testing.expect(opaque_position != null);
    try testing.expect(gi_position.? < opaque_position.?);
}

test "PassGraph compiles Forward+ schedule via RecordingBackend and rejects invalid graphs" {
    var svc = prism.PrismService.init(testing.allocator);
    defer svc.deinit();

    var rec = prism.RecordingBackend.init(testing.allocator, .{});
    defer rec.deinit();
    svc.setBackend(rec.vtable());

    const view = try svc.views.createView(1280, 720, .{});
    var graph = try prism.buildDefaultForwardPlusGraph(testing.allocator, .{
        .enable_shadows = true,
        .enable_ssao = true,
        .enable_dynamic_gi = true,
        .enable_screen_transport = true,
        .enable_volumetric = true,
        .enable_taa = true,
        .enable_motion_blur = true,
        .enable_depth_of_field = true,
        .enable_bloom = true,
    });
    defer graph.deinit();

    try svc.executeGraphForView(view, &graph);
    try testing.expectEqual(@as(u64, 1), rec.frames_begun);
    try testing.expectEqual(@as(u64, 1), rec.frames_ended);
    try testing.expectEqual(@as(u64, 1), svc.schedule_cache_misses);
    try testing.expectEqual(@as(u64, 0), svc.schedule_cache_hits);
    try testing.expectEqual(@as(usize, 14), rec.recorded_passes.items.len);
    try testing.expectEqualStrings("Shadow", rec.recorded_passes.items[0].pass_name);
    try testing.expectEqual(prism.PassKind.shadows, rec.recorded_passes.items[0].pass_kind);
    try testing.expectEqualStrings("Local Shadows", rec.recorded_passes.items[1].pass_name);
    try testing.expectEqualStrings("Dynamic GI", rec.recorded_passes.items[2].pass_name);
    try testing.expectEqual(prism.PassKind.dynamic_gi, rec.recorded_passes.items[2].pass_kind);
    try testing.expectEqualStrings("SSAO", rec.recorded_passes.items[3].pass_name);
    try testing.expectEqualStrings("Sky", rec.recorded_passes.items[4].pass_name);
    try testing.expectEqualStrings("Forward+", rec.recorded_passes.items[5].pass_name);
    try testing.expectEqualStrings("Screen Transport", rec.recorded_passes.items[6].pass_name);
    try testing.expectEqualStrings("Volumetric", rec.recorded_passes.items[7].pass_name);
    try testing.expectEqualStrings("Temporal Resolve", rec.recorded_passes.items[8].pass_name);
    try testing.expectEqual(prism.PassKind.temporal_resolve, rec.recorded_passes.items[8].pass_kind);
    try testing.expectEqualStrings("Motion Blur", rec.recorded_passes.items[9].pass_name);
    try testing.expectEqual(prism.PassKind.motion_blur, rec.recorded_passes.items[9].pass_kind);
    try testing.expectEqualStrings("Depth of Field", rec.recorded_passes.items[10].pass_name);
    try testing.expectEqual(prism.PassKind.depth_of_field, rec.recorded_passes.items[10].pass_kind);
    try testing.expectEqualStrings("Auto Exposure", rec.recorded_passes.items[11].pass_name);
    try testing.expectEqualStrings("Bloom", rec.recorded_passes.items[12].pass_name);
    try testing.expectEqualStrings("PostFX", rec.recorded_passes.items[13].pass_name);

    var ordered = try svc.beginGraphForView(view, &graph);
    try testing.expectEqual(@as(u64, 1), svc.schedule_cache_hits);
    try testing.expectError(error.UnexpectedPassKind, ordered.executePass(.post_process));
    ordered.deinit();
    try testing.expectEqual(@as(u64, 2), rec.frames_begun);
    try testing.expectEqual(@as(u64, 2), rec.frames_ended);
    try testing.expect(!(svc.views.getView(view).?).history_valid);

    // Read-before-write rejection
    var bad_rbw = prism.PassGraph.init(testing.allocator);
    defer bad_rbw.deinit();
    const r0 = try bad_rbw.declareResource(.{ .name = "uninit_hdr" });
    const acc_read = [_]prism.pass_graph.PassResourceAccess{.{ .resource = r0, .usage = .read }};
    _ = try bad_rbw.addPass(.{ .name = "BadReader", .accesses = &acc_read });
    try testing.expectError(prism.pass_graph.GraphError.ReadBeforeWrite, bad_rbw.compile(testing.allocator));

    // Cycle rejection
    var bad_cyc = prism.PassGraph.init(testing.allocator);
    defer bad_cyc.deinit();
    const dep_1 = [_]usize{1};
    const dep_0 = [_]usize{0};
    _ = try bad_cyc.addPass(.{ .name = "A", .explicit_deps = &dep_1 });
    _ = try bad_cyc.addPass(.{ .name = "B", .explicit_deps = &dep_0 });
    try testing.expectError(prism.pass_graph.GraphError.CyclicPassDependency, bad_cyc.compile(testing.allocator));
}

const DispatchProbe = struct {
    allocator: std.mem.Allocator,
    recorded: std.ArrayList(prism.PassKind) = .empty,
    fallbacks: std.ArrayList(prism.PassKind) = .empty,
    failing_kind: ?prism.PassKind = null,

    fn deinit(self: *DispatchProbe) void {
        self.recorded.deinit(self.allocator);
        self.fallbacks.deinit(self.allocator);
    }

    fn record(raw: ?*anyopaque, _: prism.RenderViewId, pass: prism.PassDesc) anyerror!void {
        const self: *DispatchProbe = @ptrCast(@alignCast(raw.?));
        if (self.failing_kind == pass.kind) return error.TestPassFailure;
        try self.recorded.append(self.allocator, pass.kind);
    }

    fn fallback(raw: ?*anyopaque, _: prism.RenderViewId, pass: prism.PassDesc) anyerror!void {
        const self: *DispatchProbe = @ptrCast(@alignCast(raw.?));
        try self.fallbacks.append(self.allocator, pass.kind);
    }
};

test "Prism dispatch invokes real handlers in compiled order and applies pass failure policies" {
    var svc = prism.PrismService.init(testing.allocator);
    defer svc.deinit();
    var backend = prism.RecordingBackend.init(testing.allocator, .{});
    defer backend.deinit();
    svc.setBackend(backend.vtable());
    const view = try svc.views.createView(64, 64, .{});

    var graph = prism.PassGraph.init(testing.allocator);
    defer graph.deinit();
    const post_dep = [_]usize{1};
    _ = try graph.addPass(.{
        .name = "post",
        .kind = .post_process,
        .explicit_deps = &post_dep,
        .failure_policy = .fallback,
    });
    _ = try graph.addPass(.{ .name = "sky", .kind = .sky });
    _ = try graph.addPass(.{
        .name = "disabled",
        .kind = .opaque_lighting,
        .enabled = false,
    });
    _ = try graph.addPass(.{
        .name = "optional",
        .kind = .motion_blur,
        .failure_policy = .skip_pass,
    });

    var probe = DispatchProbe{ .allocator = testing.allocator, .failing_kind = .post_process };
    defer probe.deinit();
    const handler = prism.PassExecutionHandler{ .ctx = &probe, .record = DispatchProbe.record, .fallback = DispatchProbe.fallback };
    var execution = try svc.beginGraphForView(view, &graph);
    defer execution.deinit();

    try testing.expectEqual(prism.PassKind.sky, execution.nextPassKind().?);
    try testing.expectEqual(prism.PassDispatchResult.recorded, try execution.dispatchNext(handler));
    try testing.expectEqual(prism.PassDispatchResult.fallback_recorded, try execution.dispatchNext(handler));
    probe.failing_kind = .motion_blur;
    try testing.expectEqual(prism.PassDispatchResult.skipped, try execution.dispatchNext(handler));
    try execution.finish();
    try testing.expectEqual(@as(?prism.PassKind, null), execution.nextPassKind());

    try testing.expectEqualSlices(prism.PassKind, &.{.sky}, probe.recorded.items);
    try testing.expectEqualSlices(prism.PassKind, &.{.post_process}, probe.fallbacks.items);
    try testing.expectEqual(@as(usize, 2), backend.recorded_passes.items.len);
    try testing.expectEqual(prism.PassKind.sky, backend.recorded_passes.items[0].pass_kind);
    try testing.expectEqual(prism.PassKind.post_process, backend.recorded_passes.items[1].pass_kind);
    try testing.expectEqual(prism.pass_graph.PassScope.view, backend.recorded_passes.items[0].scope);
}

test "Prism abort failure policy leaves graph execution incomplete" {
    var svc = prism.PrismService.init(testing.allocator);
    defer svc.deinit();
    const view = try svc.views.createView(64, 64, .{});
    var graph = prism.PassGraph.init(testing.allocator);
    defer graph.deinit();
    _ = try graph.addPass(.{ .name = "failing", .kind = .sky, .failure_policy = .abort_frame });
    var probe = DispatchProbe{ .allocator = testing.allocator, .failing_kind = .sky };
    defer probe.deinit();
    var execution = try svc.beginGraphForView(view, &graph);
    defer execution.deinit();
    try testing.expectError(error.TestPassFailure, execution.dispatchPass(.sky, .{
        .ctx = &probe,
        .record = DispatchProbe.record,
        .fallback = DispatchProbe.fallback,
    }));
    try testing.expectError(error.IncompleteGraphSchedule, execution.finish());
}

const TestCounter = struct { destroyed: usize = 0 };
fn countDestroy(ctx: ?*anyopaque, _: u64) void {
    const c: *TestCounter = @ptrCast(@alignCast(ctx.?));
    c.destroyed += 1;
}

test "PipelineCacheKey hashing, ShaderInterfaceDesc layout check, and RetirementQueue epochs" {
    const SampleUniform = extern struct { mvp: [16]f32 };
    const desc = prism.manifest.ShaderInterfaceDesc{
        .name = "pbr.vert",
        .stage = .vertex,
        .uniform_bytes = 64,
        .vertex_stride = 32,
    };
    try testing.expect(prism.manifest.validateUniformLayout(SampleUniform, desc));

    const k1 = prism.PipelineCacheKey{ .vertex_shader_hash = 11, .fragment_shader_hash = 22, .double_sided = false };
    const k2 = prism.PipelineCacheKey{ .vertex_shader_hash = 11, .fragment_shader_hash = 22, .double_sided = true };
    try testing.expect(k1.hash() != k2.hash());

    var svc = prism.PrismService.init(testing.allocator);
    defer svc.deinit();

    var counter = TestCounter{};
    try svc.retirement.retire(101, 2, &counter, countDestroy);
    try svc.retirement.retire(102, 4, &counter, countDestroy);
    try testing.expectEqual(@as(usize, 2), svc.retirement.pendingCount());

    try testing.expectEqual(@as(usize, 0), svc.notifyFrameCompleted(1));
    try testing.expectEqual(@as(usize, 1), svc.notifyFrameCompleted(2));
    try testing.expectEqual(@as(usize, 1), counter.destroyed);
    try testing.expectEqual(@as(usize, 1), svc.notifyFrameCompleted(4));
    try testing.expectEqual(@as(usize, 2), counter.destroyed);
    try testing.expectEqual(@as(usize, 0), svc.retirement.pendingCount());
}

test "RenderWorld dense upsert, prev_model tracking, culling, opaque batching, and transparent sorting" {
    var rw = prism.RenderWorld.init(testing.allocator);
    defer rw.deinit();

    const id_mat = [16]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    };
    const moved_mat = [16]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        3, 0, 0, 1,
    };

    const e1 = engine.EntityHandle{ .index = 1, .generation = 1 };
    const e2 = engine.EntityHandle{ .index = 2, .generation = 1 };
    const e3 = engine.EntityHandle{ .index = 3, .generation = 1 };
    const e4 = engine.EntityHandle{ .index = 4, .generation = 1 };

    rw.beginSync();
    try rw.upsert(e1, 10, 1, 100, id_mat, .{ 0, 0, 0 }, 1.0, false);
    try rw.upsert(e2, 10, 1, 100, id_mat, .{ 2, 0, 0 }, 1.0, false); // Same state -> batches with e1
    try rw.upsert(e3, 20, 2, 100, id_mat, .{ 0, 0, -5 }, 1.0, true); // Closer transparent
    try rw.upsert(e4, 20, 2, 100, id_mat, .{ 0, 0, -15 }, 1.0, true); // Farther transparent

    // Update e1 to verify prev_model keeps old transform
    rw.beginSync();
    try rw.upsert(e1, 10, 1, 100, moved_mat, .{ 3, 0, 0 }, 1.0, false);
    try rw.upsert(e2, 10, 1, 100, id_mat, .{ 2, 0, 0 }, 1.0, false);
    try rw.upsert(e3, 20, 2, 100, id_mat, .{ 0, 0, -5 }, 1.0, true);
    try rw.upsert(e4, 20, 2, 100, id_mat, .{ 0, 0, -15 }, 1.0, true);
    try testing.expectEqual(@as(usize, 0), rw.pruneUnseen());
    try testing.expectApproxEqAbs(@as(f32, 0.0), rw.get(e1).?.prev_model[12], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 3.0), rw.get(e1).?.curr_model[12], 1e-5);

    // Wide box frustum containing all 4 instances
    const wide_planes = [6][4]f32{
        .{ 1, 0, 0, 100 }, .{ -1, 0, 0, 100 },
        .{ 0, 1, 0, 100 }, .{ 0, -1, 0, 100 },
        .{ 0, 0, 1, 100 }, .{ 0, 0, -1, 100 },
    };
    var opq = std.ArrayList(prism.QueueEntry).empty;
    defer opq.deinit(testing.allocator);
    var trn = std.ArrayList(prism.QueueEntry).empty;
    defer trn.deinit(testing.allocator);
    var batches = std.ArrayList(prism.DrawBatch).empty;
    defer batches.deinit(testing.allocator);

    const stats = try rw.cullAndQueue(wide_planes, .{ 0, 0, 5 }, &opq, &trn, &batches, testing.allocator);
    try testing.expectEqual(@as(usize, 4), stats.total_instances);
    try testing.expectEqual(@as(usize, 2), stats.visible_opaque);
    try testing.expectEqual(@as(usize, 2), stats.visible_transparent);
    try testing.expectEqual(@as(usize, 0), stats.culled_count);
    try testing.expectEqual(@as(usize, 1), stats.opaque_batches);
    try testing.expectEqual(@as(u32, 2), batches.items[0].instance_count);

    // Transparent sorted back-to-front: e4 (z=-15) before e3 (z=-5)
    try testing.expectEqual(@as(u64, @bitCast(e4)), trn.items[0].entity_bits);
    try testing.expectEqual(@as(u64, @bitCast(e3)), trn.items[1].entity_bits);

    // Removal compaction
    try testing.expect(rw.remove(e1));
    try testing.expectEqual(@as(usize, 3), rw.count());
    try testing.expect(rw.get(e1) == null);
    try testing.expect(rw.get(e4) != null);
}

test "RenderWorld queues keep finite depth order around a NaN bounds center" {
    var rw = prism.RenderWorld.init(testing.allocator);
    defer rw.deinit();
    const id_mat = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const nan = std.math.nan(f32);
    const handle = struct {
        fn of(index: u32) engine.EntityHandle {
            return .{ .index = index, .generation = 1 };
        }
    }.of;

    // A NaN bounds center passes the frustum test (no plane comparison is true) and yields a NaN distance.
    rw.beginSync();
    try rw.upsert(handle(1), 20, 2, 100, id_mat, .{ 0, 0, -5 }, 1.0, true); // dist_sq 100
    try rw.upsert(handle(2), 20, 2, 100, id_mat, .{ 0, 0, nan }, 1.0, true); // NaN
    try rw.upsert(handle(3), 20, 2, 100, id_mat, .{ 0, 0, -15 }, 1.0, true); // dist_sq 400
    try rw.upsert(handle(4), 20, 2, 100, id_mat, .{ 0, 0, -1 }, 1.0, true); // dist_sq 36
    try rw.upsert(handle(5), 10, 1, 100, id_mat, .{ 0, 0, -15 }, 1.0, false); // dist_sq 400
    try rw.upsert(handle(6), 10, 1, 100, id_mat, .{ 0, 0, nan }, 1.0, false); // NaN
    try rw.upsert(handle(7), 10, 1, 100, id_mat, .{ 0, 0, -5 }, 1.0, false); // dist_sq 100

    const wide_planes = [6][4]f32{
        .{ 1, 0, 0, 100 }, .{ -1, 0, 0, 100 },
        .{ 0, 1, 0, 100 }, .{ 0, -1, 0, 100 },
        .{ 0, 0, 1, 100 }, .{ 0, 0, -1, 100 },
    };
    var opq = std.ArrayList(prism.QueueEntry).empty;
    defer opq.deinit(testing.allocator);
    var trn = std.ArrayList(prism.QueueEntry).empty;
    defer trn.deinit(testing.allocator);
    var batches = std.ArrayList(prism.DrawBatch).empty;
    defer batches.deinit(testing.allocator);
    _ = try rw.cullAndQueue(wide_planes, .{ 0, 0, 5 }, &opq, &trn, &batches, testing.allocator);

    // NaN sorts as infinitely far: first back-to-front, last front-to-back.
    const expected_transparent = [_]u32{ 2, 3, 1, 4 };
    try testing.expectEqual(expected_transparent.len, trn.items.len);
    for (expected_transparent, trn.items) |index, entry| {
        try testing.expectEqual(@as(u64, @bitCast(handle(index))), entry.entity_bits);
    }
    const expected_opaque = [_]u32{ 7, 5, 6 };
    try testing.expectEqual(expected_opaque.len, opq.items.len);
    for (expected_opaque, opq.items) |index, entry| {
        try testing.expectEqual(@as(u64, @bitCast(handle(index))), entry.entity_bits);
    }
}

test "RenderWorld entity churn keeps free slots in the entity index" {
    var rw = prism.RenderWorld.init(testing.allocator);
    defer rw.deinit();
    const id_mat = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const kept = [_]engine.EntityHandle{ .{ .index = 1, .generation = 1 }, .{ .index = 2, .generation = 1 } };
    // Each frame syncs the long-lived entities plus one spawned in a reused index with a new generation; the
    // previous one is pruned. Handles embed the generation, so the index never sees a removed key again.
    for (1..2_001) |generation| {
        rw.beginSync();
        for (kept) |entity| try rw.upsert(entity, 10, 1, 100, id_mat, .{ 0, 0, 0 }, 1.0, false);
        try rw.upsert(.{ .index = 3, .generation = @intCast(generation) }, 10, 1, 100, id_mat, .{ 0, 0, 0 }, 1.0, false);
        _ = rw.pruneUnseen();
    }
    try testing.expectEqual(@as(usize, 3), rw.count());
    try testing.expect(rw.get(.{ .index = 3, .generation = 2_000 }) != null);
    // Tombstones must not take over the free slots, or every lookup of a new entity probes the whole table.
    const map = &rw.entity_to_slot;
    var free: usize = 0;
    for (map.metadata.?[0..map.capacity()]) |slot| {
        if (slot.isFree()) free += 1;
    }
    try testing.expect(free * 4 >= map.capacity() - map.count());
}

test "Stage 03 coordinates, Halton jitter, motion vectors, odd-dim Hi-Z pyramid, and TemporalHistoryManager" {
    // Halton jitter within [-0.5, +0.5] pixels
    for (0..16) |f| {
        const j = prism.coordinates.haltonJitter(f, 1280, 720);
        try testing.expect(j.px[0] >= -0.5 and j.px[0] <= 0.5);
        try testing.expect(j.px[1] >= -0.5 and j.px[1] <= 0.5);
    }

    // Linear depth reconstruction at near (0.0) and far (1.0)
    try testing.expectApproxEqAbs(@as(f32, 0.2), prism.coordinates.linearizeDepth(0.0, 0.2, 100.0), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 100.0), prism.coordinates.linearizeDepth(1.0, 0.2, 100.0), 1e-3);

    // Analytic motion vector for an object translating +0.5 in X under identity clip_from_world
    const id_m = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    var moved_m = id_m;
    moved_m[12] = 0.5;
    const mv = prism.coordinates.computeMotionVector(id_m, id_m, moved_m, id_m, .{ 0, 0, 0 }).?;
    try testing.expectApproxEqAbs(@as(f32, 0.25), mv[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), mv[1], 1e-5);

    // Odd-dimension (5x3) Hi-Z pyramid preserves minimum depth at boundary texel (4, 2)
    var depth: [15]f32 = @splat(0.9);
    depth[2 * 5 + 4] = 0.15;
    var hiz = prism.HiZPyramid.init(testing.allocator);
    defer hiz.deinit();
    try hiz.buildFromDepth(&depth, 5, 3);
    try testing.expect(hiz.mipCount() >= 3);
    try testing.expectApproxEqAbs(@as(f32, 0.15), hiz.sampleMip(hiz.mipCount() - 1, 0, 0).?, 1e-5);

    // IGN determinism & range
    const n0 = prism.temporal.interleavedGradientNoise(12, 34, 0);
    try testing.expect(n0 >= 0.0 and n0 < 1.0);
    try testing.expectEqual(n0, prism.temporal.interleavedGradientNoise(12, 34, 0));

    // Disocclusion & RGB clamp
    try testing.expect(!prism.temporal.isDisoccluded(10.0, 10.1, .{ 0, 1, 0 }, .{ 0, 1, 0 }, 0.05, 0.9));
    try testing.expect(prism.temporal.isDisoccluded(10.0, 15.0, .{ 0, 1, 0 }, .{ 0, 1, 0 }, 0.05, 0.9));
    const cl = prism.temporal.clampHistoryRgb(.{ 2.0, -0.5, 0.4 }, .{ 0.1, 0.1, 0.1 }, .{ 1.0, 1.0, 1.0 });
    try testing.expectApproxEqAbs(@as(f32, 1.0), cl[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.1), cl[1], 1e-5);

    // TemporalHistoryManager resize + camera-cut invalidation
    var thm = prism.TemporalHistoryManager.init(testing.allocator);
    defer thm.deinit();
    const vid = prism.RenderViewId{ .index = 0, .generation = 1 };
    const s1 = try thm.updateView(vid, 1280, 720, id_m, .{ 0, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 0 }, 1.0, false);
    try testing.expect(s1.cut_detected);
    const s2 = try thm.updateView(vid, 1280, 720, id_m, .{ 0.1, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 0 }, 1.0, false);
    try testing.expect(!s2.cut_detected);
    try testing.expectEqual(@as(u64, 2), s2.valid_frames);
    // Teleport > camera_cut_distance resets history
    const s3 = try thm.updateView(vid, 1280, 720, id_m, .{ 25.0, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 0 }, 1.0, false);
    try testing.expect(s3.cut_detected);
    try testing.expectEqual(@as(u64, 1), s3.valid_frames);
    // A large turn in place is also a cut, even though the camera did not translate.
    const s4 = try thm.updateView(vid, 1280, 720, id_m, .{ 25.0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 0 }, 1.0, false);
    try testing.expect(s4.cut_detected);
    try testing.expectEqual(@as(u64, 1), s4.valid_frames);
}

test "temporal history rejects depth and normal disocclusion and resets on resize or camera cut" {
    try testing.expect(!prism.temporal.isDisoccluded(8.0, 8.05, .{ 0, 1, 0 }, .{ 0, 1, 0 }, 0.05, 0.9));
    try testing.expect(prism.temporal.isDisoccluded(8.0, 10.0, .{ 0, 1, 0 }, .{ 0, 1, 0 }, 0.05, 0.9));
    try testing.expect(prism.temporal.isDisoccluded(8.0, 8.0, .{ 0, 1, 0 }, .{ 1, 0, 0 }, 0.05, 0.9));

    var manager = prism.TemporalHistoryManager.init(testing.allocator);
    defer manager.deinit();
    const view = prism.RenderViewId{ .index = 5, .generation = 2 };
    const identity = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const first = try manager.updateView(view, 320, 180, identity, .{ 0, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 0 }, 1.0, false);
    try testing.expect(first.cut_detected);
    const steady = try manager.updateView(view, 320, 180, identity, .{ 0.1, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 0 }, 1.0, false);
    try testing.expect(!steady.cut_detected);
    try testing.expectEqual(@as(u64, 2), steady.valid_frames);
    const resized = try manager.updateView(view, 321, 180, identity, .{ 0.1, 0, 0 }, .{ 0, 0, -1 }, .{ 0, 0 }, 1.0, false);
    try testing.expect(resized.cut_detected);
    try testing.expectEqual(@as(u64, 1), resized.valid_frames);
    const turned = try manager.updateView(view, 321, 180, identity, .{ 0.1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 0 }, 1.0, false);
    try testing.expect(turned.cut_detected);
    try testing.expectEqual(@as(u64, 1), turned.valid_frames);
}

test "Stage 04 shadows (PSSM cascades, texel snapping, PCSS, local atlas, cache) and Stage 05 photometry" {
    // PSSM cascades strictly increasing and bounded by max_shadow_distance
    const splits = prism.shadows.computeCascadeSplits(0.2, 200.0, 120.0, 4, 0.75);
    try testing.expect(splits[0] > 0.2 and splits[0] < splits[1]);
    try testing.expect(splits[1] < splits[2] and splits[2] < splits[3]);
    try testing.expectApproxEqAbs(@as(f32, 120.0), splits[3], 1e-3);

    // Texel snapping stabilizes origin
    const snapped = prism.shadows.snapCascadeOrigin(.{ 1.37, -2.12 }, 0.25);
    try testing.expectApproxEqAbs(@as(f32, 1.25), snapped[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -2.25), snapped[1], 1e-5);

    // PCSS contact hardening: further blocker-to-receiver distance widens penumbra
    const p_close = prism.shadows.estimatePcssPenumbra(10.2, 10.0, 0.04, 1.0, 16.0);
    const p_far = prism.shadows.estimatePcssPenumbra(20.0, 10.0, 0.04, 1.0, 16.0);
    try testing.expect(p_far >= p_close);

    // Guarded tile UVs stay strictly inside tile bounds
    const uv = prism.shadows.computeGuardedTileUv(1, 1, 512, 2048, 2.0);
    try testing.expect(uv[0] > 0.25 and uv[2] < 0.5);

    // Importance-ranked local shadow atlas with overflow reporting
    const cands = [_]prism.shadows.ShadowLightCandidate{
        .{ .light_id = 1, .is_point = true, .distance_to_camera = 5.0, .intensity_lumens = 2000.0, .range = 12.0 },
        .{ .light_id = 2, .is_point = false, .distance_to_camera = 3.0, .intensity_lumens = 1500.0, .range = 10.0 },
        .{ .light_id = 3, .is_point = true, .distance_to_camera = 40.0, .intensity_lumens = 500.0, .range = 8.0 },
    };
    var allocs = std.ArrayList(prism.shadows.AtlasTileAllocation).empty;
    defer allocs.deinit(testing.allocator);
    const astats = try prism.shadows.planLocalShadowAtlas(testing.allocator, &cands, 8, 512, &allocs);
    try testing.expectEqual(@as(usize, 2), astats.allocated_lights);
    try testing.expectEqual(@as(usize, 1), astats.evicted_lights);
    try testing.expectEqual(@as(u32, 7), astats.used_tiles);

    // Static shadow cache reuse & invalidation
    var cache = prism.shadows.ShadowCacheTable.init(testing.allocator);
    defer cache.deinit();
    try testing.expect(!(try cache.canReuse(1, 0xABCD)));
    try testing.expect(try cache.canReuse(1, 0xABCD));
    try testing.expect(!(try cache.canReuse(1, 0xABCE)));

    // Stage 05 photometry: Sunny 16 rule (f/16, 1/100s, ISO 100 -> EV100 ~= 14.64)
    const ev = prism.photometry.ev100FromCamera(16.0, 1.0 / 100.0, 100.0);
    try testing.expect(ev > 14.0 and ev < 15.0);
    try testing.expect(prism.photometry.exposureFromEv100(ev) > 0.0);
    try testing.expectApproxEqAbs(@as(f32, 0.0), prism.photometry.smoothDistanceAttenuation(10.0, 10.0), 1e-6);
    try testing.expect(prism.photometry.smoothDistanceAttenuation(2.0, 10.0) > 0.2);
    try testing.expect(prism.photometry.specularAaRoughness(0.1, 0.05, 0.18) > 0.1);
}

test "local shadow atlas ranking stays ordered when a light's importance is NaN" {
    const nan = std.math.nan(f32);
    // Same distance and range, so importance follows intensity; light 3 has a NaN intensity (bad input).
    const cands = [_]prism.shadows.ShadowLightCandidate{
        .{ .light_id = 1, .is_point = false, .distance_to_camera = 4.0, .intensity_lumens = 500.0, .range = 10.0 },
        .{ .light_id = 2, .is_point = false, .distance_to_camera = 4.0, .intensity_lumens = 300.0, .range = 10.0 },
        .{ .light_id = 3, .is_point = false, .distance_to_camera = 4.0, .intensity_lumens = nan, .range = 10.0 },
        .{ .light_id = 4, .is_point = false, .distance_to_camera = 4.0, .intensity_lumens = 700.0, .range = 10.0 },
    };
    var allocs = std.ArrayList(prism.shadows.AtlasTileAllocation).empty;
    defer allocs.deinit(testing.allocator);
    // Two tiles: the two most important valid lights get them; the NaN light ranks last.
    const stats = try prism.shadows.planLocalShadowAtlas(testing.allocator, &cands, 2, 512, &allocs);
    try testing.expectEqual(@as(usize, 2), stats.allocated_lights);
    try testing.expectEqual(@as(usize, 2), stats.evicted_lights);
    try testing.expectEqual(@as(u64, 4), allocs.items[0].light_id);
    try testing.expectEqual(@as(u64, 1), allocs.items[1].light_id);
}

test "Stage 06 reflections, Stage 07 atmosphere/froxels, and Stage 08 baked GI/SH9 probe volumes" {
    // Stage 06: box-projected reflection probe, SSR confidence blend, specular occlusion, dynamic res
    const probe = prism.reflections.ReflectionProbe{
        .id = 1,
        .position = .{ 0, 2, 0 },
        .box_min = .{ -5, 0, -5 },
        .box_max = .{ 5, 4, 5 },
        .blend_distance = 1.0,
    };
    const proj_r = prism.reflections.boxProjectReflection(.{ 2, 1, 0 }, .{ 1, 0, 0 }, probe.box_min, probe.box_max, probe.position);
    const plen = @sqrt(proj_r[0] * proj_r[0] + proj_r[1] * proj_r[1] + proj_r[2] * proj_r[2]);
    try testing.expectApproxEqAbs(@as(f32, 1.0), plen, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.0), prism.reflections.probeInfluenceWeight(probe, .{ 0, 2, 0 }), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), prism.reflections.probeInfluenceWeight(probe, .{ 10, 2, 0 }), 1e-5);

    const ssr_c = prism.reflections.computeSsrConfidence(.{ 0.5, 0.5 }, 0.2, 0.8, 0.1);
    try testing.expect(ssr_c > 0.5 and ssr_c < 1.0);
    const blended = prism.reflections.blendSsrWithProbe(.{ 1, 0, 0 }, .{ 0, 0, 1 }, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), blended[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), blended[2], 1e-5);
    try testing.expect(prism.reflections.computeSpecularOcclusion(0.5, 0.8, 0.2) > 0.4);

    var dyn = prism.reflections.DynamicResolutionController{};
    try testing.expect(dyn.update(16.5) < 1.0); // Exceeds target+hysteresis -> scales down

    // Stage 07: Rayleigh/Mie sky, froxel depth slicing, fog zero-density identity, local fog volumes
    const sky_rad = prism.atmosphere.evaluateSkyRadiance(.{}, .{ 0, 1, 0 }, .{ 0, 0.8, 0.6 });
    try testing.expect(sky_rad[2] > sky_rad[0]); // Blue Rayleigh zenith scatter > red
    const d0 = prism.atmosphere.froxelSliceDepth(0, 64, 0.2, 120.0);
    const d64 = prism.atmosphere.froxelSliceDepth(64, 64, 0.2, 120.0);
    try testing.expectApproxEqAbs(@as(f32, 0.2), d0, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 120.0), d64, 1e-2);
    const fog_id = prism.atmosphere.composeFogRadiance(.{ 0.4, 0.5, 0.6 }, .{ 0, 0, 0 }, 1.0);
    try testing.expectApproxEqAbs(@as(f32, 0.4), fog_id[0], 1e-6);
    const fog_vol = prism.atmosphere.LocalFogVolume{ .shape = .box, .center = .{ 0, 2, 0 }, .half_extents = .{ 4, 2, 4 }, .density = 0.2 };
    try testing.expect(prism.atmosphere.evaluateLocalFogDensity(fog_vol, .{ 0, 2, 0 }) > 0.15);
    try testing.expectApproxEqAbs(@as(f32, 0.0), prism.atmosphere.evaluateLocalFogDensity(fog_vol, .{ 20, 2, 0 }), 1e-6);

    // Stage 08: BakedLightAssetHeader staleness, SH9 irradiance, ProbeVolume sampling, lightmap dilation
    const hdr = prism.baked_gi.BakedLightAssetHeader{ .scene_revision = 10, .light_revision = 20, .material_revision = 30 };
    try testing.expect(!hdr.isStale(10, 20, 30));
    try testing.expect(hdr.isStale(10, 21, 30));

    var vol = try prism.baked_gi.IrradianceProbeVolume.init(testing.allocator, .{ 0, 0, 0 }, .{ 2, 2, 2 }, .{ 2, 2, 2 });
    defer vol.deinit();
    for (vol.probes) |*p| {
        p.sh.addDirectional(.{ 0, 1, 0 }, .{ 1.0, 0.8, 0.6 }, 1.0);
    }
    const irr_up = vol.sampleIrradiance(.{ 1, 1, 1 }, .{ 0, 1, 0 });
    try testing.expect(irr_up[0] > 0.5 and irr_up[0] > irr_up[2]);

    var lm = [_][4]f32{
        .{ 1, 0, 0, 1 }, .{ 0, 0, 0, 0 },
        .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 },
    };
    try prism.baked_gi.dilateLightmapRgba(testing.allocator, &lm, 2, 2, 2);
    try testing.expectApproxEqAbs(@as(f32, 1.0), lm[3][0], 1e-5);
}

const HookLog = struct { order: [2]u8 = .{ 0, 0 }, len: usize = 0, epoch: u64 = 0 };
fn hookFirst(ctx: ?*anyopaque, frame_ctx: *prism.RenderExtensionContext) !void {
    const l: *HookLog = @ptrCast(@alignCast(ctx.?));
    l.order[l.len] = 1;
    l.len += 1;
    l.epoch = frame_ctx.frame_epoch;
    const view = frame_ctx.scene_color orelse return error.MissingExtensionResource;
    const attachments = [_]graphics.gpu.ColorAttachment{.{ .target = .{ .view = view }, .load = .load }};
    try frame_ctx.frame.recorder.beginRenderPass(.{ .label = "plugin hook first", .color_attachments = &attachments });
    try frame_ctx.frame.recorder.endRenderPass();
}
fn hookSecond(ctx: ?*anyopaque, frame_ctx: *prism.RenderExtensionContext) !void {
    const l: *HookLog = @ptrCast(@alignCast(ctx.?));
    l.order[l.len] = 2;
    l.len += 1;
    const view = frame_ctx.scene_color orelse return error.MissingExtensionResource;
    const attachments = [_]graphics.gpu.ColorAttachment{.{ .target = .{ .view = view }, .load = .load }};
    try frame_ctx.frame.recorder.beginRenderPass(.{ .label = "plugin hook second", .color_attachments = &attachments });
    try frame_ctx.frame.recorder.endRenderPass();
}

test "Stage 10 ExtensionRegistry ordering, owner revocation, and QualityPreset matrix" {
    var svc = prism.PrismService.init(testing.allocator);
    defer svc.deinit();

    var log_state = HookLog{};
    const accesses = [_]prism.ExtensionResourceAccess{
        .{ .resource = .scene_color, .mode = .read_write },
        .{ .resource = .depth, .mode = .read },
    };
    try svc.extensions.registerHook(.{ .id = "ext.b", .owner_id = 42, .point = .before_tonemap, .priority = 20, .accesses = &accesses, .ctx = &log_state, .execute = hookSecond });
    try svc.extensions.registerHook(.{ .id = "ext.a", .owner_id = 42, .point = .before_tonemap, .priority = 10, .accesses = &accesses, .ctx = &log_state, .execute = hookFirst });
    try testing.expectError(error.DuplicateRenderHook, svc.extensions.registerHook(.{ .id = "ext.a", .owner_id = 99, .point = .before_tonemap, .execute = hookFirst }));

    var recorder = graphics.gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    var texture_store = graphics.textures.TextureStore.init(testing.allocator);
    defer texture_store.deinit(null);
    var frame_input = graphics.frame.FrameInput{
        .device = undefined,
        .recorder = &recorder,
        .textures = &texture_store,
        .target = .{ .width = 640, .height = 360, .dpi_scale = 1.0, .color_format = .rgba8_unorm },
        .clear = .{},
        .draw_commands = &.{},
    };
    const view_id = prism.RenderViewId{ .index = 0, .generation = 1 };
    const view = try svc.views.createView(640, 360, .{});
    try testing.expectEqual(view_id, view);
    var execution = prism.RenderExtensionContext{
        .point = .before_tonemap,
        .view_id = view,
        .frame_epoch = 1,
        .frame = &frame_input,
        .scene_color = .{ .index = 3, .generation = 1 },
        .depth = .{ .index = 4, .generation = 1 },
    };
    const ran = try svc.executeExtensions(&execution);
    try testing.expectEqual(@as(usize, 2), ran);
    try testing.expectEqual(@as(u8, 1), log_state.order[0]);
    try testing.expectEqual(@as(u8, 2), log_state.order[1]);
    try testing.expectEqual(@as(u64, 1), log_state.epoch);
    try testing.expectEqual(@as(usize, 4), recorder.slice().len);

    try testing.expectError(error.InvalidExtensionResourceAccess, svc.extensions.registerHook(.{
        .id = "ext.invalid",
        .owner_id = 9,
        .point = .after_tonemap,
        .accesses = &.{.{ .resource = .scene_color, .mode = .read }},
        .execute = hookFirst,
    }));

    try testing.expectEqual(@as(usize, 2), svc.extensions.unregisterByOwner(42));
    try testing.expectEqual(@as(usize, 0), svc.extensions.count());

    const low = prism.extensions.presetConfig(.low);
    const high = prism.extensions.presetConfig(.high);
    try testing.expectEqual(@as(u32, 2), low.shadow_cascades);
    try testing.expect(!low.pcss_enabled);
    try testing.expectEqual(@as(u32, 4), high.shadow_cascades);
    try testing.expect(high.pcss_enabled);
}

var plugin_hook_cleanup_verified = false;

fn lifecycleHook(_: ?*anyopaque, _: *prism.RenderExtensionContext) !void {}

fn verifyPluginHookCleanup(context: *anyopaque, _: u64) void {
    const app: *engine.App = @ptrCast(@alignCast(context));
    const service = app.resources.get(prism.PrismService) orelse return;
    plugin_hook_cleanup_verified = service.extensions.count() == 0;
}

test "plugin-owned Prism hooks register through App and revoke on shutdown" {
    const PrismPlugin = struct {
        pub const id = "tests.prism_owned_hook";
        pub const required_capabilities = &.{"engine.render.prism/1"};

        pub fn build(app: *engine.App) !void {
            try app.registerPluginCleanup(@ptrCast(app), verifyPluginHookCleanup);
            try prism.registerPluginHook(app, .{
                .id = "tests.prism_overlay",
                .owner_id = 0,
                .point = .after_tonemap,
                .accesses = &.{.{ .resource = .frame_color, .mode = .write }},
                .execute = lifecycleHook,
            });
        }
    };

    plugin_hook_cleanup_verified = false;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prism.module());
    try app.addPlugin(PrismPlugin);
    try app.initialize();
    const service = app.resources.get(prism.PrismService).?;
    try testing.expectEqual(@as(usize, 1), service.extensions.count());
    app.shutdown();
    try testing.expect(plugin_hook_cleanup_verified);
}

test "ShaderCatalog validation, FrameSnapshot immutability, IncrementalExtractor, and MultiViewSet" {
    try testing.expect(prism.shader_catalog.validateCatalog());
    const pbr_vs = prism.shader_catalog.findShader("pbr.vert").?;
    try testing.expectEqual(@as(usize, 32), pbr_vs.interface.vertex_stride);
    const giz_vs = prism.shader_catalog.findShader("gizmo.vert").?;
    try testing.expectEqual(@as(usize, 28), giz_vs.interface.vertex_stride);

    var rw = prism.RenderWorld.init(testing.allocator);
    defer rw.deinit();
    const id_m = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const e1 = engine.EntityHandle{ .index = 1, .generation = 1 };
    const e2 = engine.EntityHandle{ .index = 2, .generation = 1 };
    rw.beginSync();
    try rw.upsert(e1, 1, 1, 1, id_m, .{ 0, 0, 0 }, 1.0, false);
    try rw.upsert(e2, 2, 2, 1, id_m, .{ 2, 0, 0 }, 1.0, false);

    // Immutable FrameSnapshot survives RenderWorld mutation
    var snap = try prism.snapshot.FrameSnapshot.publishFrom(testing.allocator, 7, 1, &rw);
    defer snap.deinit();
    try testing.expect(rw.remove(e1));
    try testing.expectEqual(@as(usize, 1), rw.count());
    try testing.expectEqual(@as(usize, 2), snap.instances.len);

    // IncrementalExtractor detects unchanged vs updated vs full-resync
    var ext = prism.snapshot.IncrementalExtractor.init(testing.allocator);
    defer ext.deinit();
    var st1 = prism.snapshot.ExtractionStats{};
    try testing.expect(try ext.shouldUpload(@bitCast(e1), 1, &st1));
    ext.finishPass(&st1);
    try testing.expect(st1.was_full_resync);

    var st2 = prism.snapshot.ExtractionStats{};
    try testing.expect(!(try ext.shouldUpload(@bitCast(e1), 1, &st2)));
    try testing.expect(try ext.shouldUpload(@bitCast(e1), 2, &st2));
    ext.finishPass(&st2);
    try testing.expect(!st2.was_full_resync);
    try testing.expectEqual(@as(usize, 1), st2.unchanged);
    try testing.expectEqual(@as(usize, 1), st2.updated);

    // MultiViewSet maintains independent exposure per view
    var mvs = prism.snapshot.MultiViewSet.init(testing.allocator);
    defer mvs.deinit();
    const v_main = prism.RenderViewId{ .index = 0, .generation = 1 };
    const v_pip = prism.RenderViewId{ .index = 1, .generation = 1 };
    try mvs.addView(.{ .view_id = v_main, .label = "main", .exposure_ev100 = 12.0 });
    try mvs.addView(.{ .view_id = v_pip, .label = "editor_preview", .exposure_ev100 = 10.0, .is_offscreen = true });
    try testing.expect(mvs.setViewExposure(v_pip, 14.5));
    try testing.expectApproxEqAbs(@as(f32, 12.0), mvs.views.items[0].exposure_ev100, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 14.5), mvs.views.items[1].exposure_ev100, 1e-5);
}

test "Phase C PCSS blocker search, shadow caster culling, area lights, IES, and material lobes" {
    // PCSS blocker search over a synthetic 8x8 depth map with a blocker at depth 0.3
    var depth_map: [64]f32 = @splat(0.9);
    depth_map[4 * 8 + 4] = 0.3;
    depth_map[4 * 8 + 3] = 0.35;
    const br = prism.shadows.pcssBlockerSearch(&depth_map, 8, 8, .{ 0.5, 0.5 }, 0.6, 2.0, 16, 0.5);
    try testing.expect(br.blocker_count > 0);
    try testing.expect(br.avg_blocker_depth < 0.4);

    // Shadow caster frustum culling (box [-10, 10]^3)
    const planes = [6][4]f32{
        .{ 1, 0, 0, 10 }, .{ -1, 0, 0, 10 },
        .{ 0, 1, 0, 10 }, .{ 0, -1, 0, 10 },
        .{ 0, 0, 1, 10 }, .{ 0, 0, -1, 10 },
    };
    const casters = [_]prism.shadows.ShadowCasterSphere{
        .{ .caster_id = 1, .center = .{ 0, 0, 0 }, .radius = 1.0 },
        .{ .caster_id = 2, .center = .{ 50, 0, 0 }, .radius = 1.0 },
        .{ .caster_id = 3, .center = .{ 0, 0, 0 }, .radius = 1.0, .casts_shadows = false },
    };
    var visible = std.ArrayList(usize).empty;
    defer visible.deinit(testing.allocator);
    const culled = try prism.shadows.cullShadowCasters(testing.allocator, &casters, planes, &visible);
    try testing.expectEqual(@as(usize, 2), culled);
    try testing.expectEqual(@as(usize, 1), visible.items.len);
    try testing.expectEqual(@as(usize, 0), visible.items[0]);

    // Stage 05: Rectangular area light diffuse/specular, IES profile, layer masks, clearcoat & sheen
    const area_l = prism.area_lights.RectAreaLight{
        .position = .{ 0, 3, 0 },
        .right = .{ 1, 0, 0 },
        .up = .{ 0, 0, 1 },
        .normal = .{ 0, -1, 0 },
        .half_width = 1.5,
        .half_height = 1.0,
        .luminance_nits = 800.0,
    };
    const diff = prism.area_lights.evaluateRectAreaLightDiffuse(area_l, .{ 0, 0, 0 }, .{ 0, 1, 0 });
    try testing.expect(diff[0] > 10.0);
    const spec = prism.area_lights.evaluateRectAreaLightSpecular(area_l, .{ 0, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 1, 0 }, 0.25);
    try testing.expect(spec[0] > 0.0);

    const ies = prism.area_lights.IesProfile{ .samples = &.{ 1.0, 0.5, 0.0 } };
    try testing.expectApproxEqAbs(@as(f32, 1.0), ies.sampleIntensity(1.0), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.5), ies.sampleIntensity(0.0), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.0), ies.sampleIntensity(-1.0), 1e-4);

    const m1 = prism.area_lights.LightLayerMask{ .bits = 0b0010 };
    const m2 = prism.area_lights.LightLayerMask{ .bits = 0b0100 };
    try testing.expect(!m1.overlaps(m2));
    try testing.expect(m1.overlaps(prism.area_lights.LightLayerMask.ALL));

    try testing.expect(prism.area_lights.evaluateClearcoatLobe(1.0, 0.1, 1.0, 1.0) > 0.0);
    const sheen = prism.area_lights.evaluateSheenLobe(.{ 1.0, 0.8, 0.6 }, 0.5, 0.3);
    try testing.expect(sheen[0] > 0.0);
}

test "Phase D MaterialShaderRegistry hot-reload transactions, PickingTarget, SelectionSet, and ViewMemoryReport" {
    var reg = prism.editor_api.MaterialShaderRegistry.init(testing.allocator);
    defer reg.deinit();
    try reg.register(.{ .id = 7, .name = "custom_water", .active_pipeline = 100, .fallback_pipeline = 1 });
    try reg.beginHotReload(7, 200);
    // Rollback preserves last-good pipeline 100
    try reg.rollbackHotReload(7);
    try testing.expectEqual(@as(?u64, 100), reg.activePipeline(7));
    // Commit swaps to 201 and returns 100 for deferred retirement
    try reg.beginHotReload(7, 201);
    const commit = try reg.commitHotReload(7);
    try testing.expectEqual(@as(u64, 100), commit.superseded_pipeline);
    try testing.expectEqual(@as(u64, 2), commit.new_revision);
    try testing.expectEqual(@as(?u64, 201), reg.activePipeline(7));

    var pick = try prism.editor_api.PickingTarget.init(testing.allocator, 16, 16);
    defer pick.deinit();
    pick.writeEntityId(5, 6, 42);
    try testing.expectEqual(@as(?u64, 42), pick.pickEntityAt(5, 6));
    try testing.expectEqual(@as(?u64, null), pick.pickEntityAt(0, 0));

    var sel = prism.editor_api.SelectionSet.init(testing.allocator);
    defer sel.deinit();
    try sel.select(42);
    try testing.expect(sel.isSelected(42));
    try testing.expect(sel.deselect(42));
    try testing.expect(!sel.isSelected(42));

    const mem = prism.editor_api.estimateViewMemoryBytes(1920, 1080, true, true, true, true);
    try testing.expect(mem.totalBytes() > 40 * 1024 * 1024);
}

test "lighting hardening: probe directional visibility moments" {
    const near = prism.baked_gi.ProbeVisibilityMoments{
        .mean_distance = 1,
        .mean_distance_squared = 1,
        .valid = true,
    };
    try testing.expectApproxEqAbs(@as(f32, 1), near.weight(0.5), 1e-5);
    try testing.expect(near.weight(2) < 0.01);
    try testing.expectEqual(@as(usize, 0), prism.baked_gi.probeVisibilitySector(.{ 1, 0, 0 }));
    try testing.expectEqual(@as(usize, 1), prism.baked_gi.probeVisibilitySector(.{ -1, 0, 0 }));
    const unknown = prism.baked_gi.ProbeVisibilityMoments{};
    try testing.expectEqual(@as(f32, 1), unknown.weight(10));
}

fn mulMat4(a: [16]f32, b: [16]f32) [16]f32 {
    var out: [16]f32 = undefined;
    for (0..4) |col| {
        for (0..4) |row| {
            var sum: f32 = 0;
            for (0..4) |k| sum += a[k * 4 + row] * b[col * 4 + k];
            out[col * 4 + row] = sum;
        }
    }
    return out;
}

test "transparent plugins keep the jittered scene camera until the temporal resolve" {
    const identity = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    var view = identity;
    view[14] = -5;
    var proj = identity;
    proj[0] = 1.2;
    proj[5] = 1.2;
    proj[10] = -1.002;
    proj[11] = -1;
    proj[14] = -0.2002;
    proj[15] = 0;
    const unjittered_view_proj = mulMat4(proj, view);
    const jitter = prism.coordinates.haltonJitter(0, 96, 96);
    const jittered_proj = prism.coordinates.applyProjectionJitter(proj, jitter.ndc);
    const jittered_view_proj = mulMat4(jittered_proj, view);
    try testing.expect(!std.mem.eql(f32, &unjittered_view_proj, &jittered_view_proj));

    const before = prism.coordinates.extensionCamera(null, jittered_proj, jittered_view_proj);
    try testing.expectEqual(jittered_proj, before.proj_matrix);
    try testing.expectEqual(jittered_view_proj, before.view_proj);
    try testing.expectEqual(jittered_view_proj, before.depth_view_proj);

    const after = prism.coordinates.extensionCamera(.{ .proj = proj, .view_proj = unjittered_view_proj }, jittered_proj, jittered_view_proj);
    try testing.expectEqual(proj, after.proj_matrix);
    try testing.expectEqual(unjittered_view_proj, after.view_proj);
    try testing.expectEqual(jittered_view_proj, after.depth_view_proj);
    try testing.expect(!std.mem.eql(f32, &unjittered_view_proj, &after.depth_view_proj));
}

test "transparent plugin depths merge between renderer meshes in both camera directions" {
    const draw_phase = prism.draw_phase;
    const camera = [3]f32{ 0, 0, 0 };
    const forward = [3]f32{ 0, 0, -1 };
    const reverse = [3]f32{ 0, 0, 1 };
    // Glass at z=-8 and z=-2, particle at z=-5. Camera looks toward -Z, so z=-8 is farther.
    const far_glass = draw_phase.cameraDepth(.{ 0, 0, -8 }, camera, forward);
    const particle = draw_phase.cameraDepth(.{ 0, 0, -5 }, camera, forward);
    const near_glass = draw_phase.cameraDepth(.{ 0, 0, -2 }, camera, forward);
    const merged = try draw_phase.mergeTransparent(testing.allocator, &.{ far_glass, near_glass }, &.{particle});
    defer testing.allocator.free(merged);
    try testing.expectEqual(@as(usize, 3), merged.len);
    try testing.expect(merged[0] == .engine and merged[0].engine == 0);
    try testing.expect(merged[1] == .plugin and merged[1].plugin == 0);
    try testing.expect(merged[2] == .engine and merged[2].engine == 1);

    const far_r = draw_phase.cameraDepth(.{ 0, 0, -2 }, camera, reverse);
    const particle_r = draw_phase.cameraDepth(.{ 0, 0, -5 }, camera, reverse);
    const near_r = draw_phase.cameraDepth(.{ 0, 0, -8 }, camera, reverse);
    const merged_r = try draw_phase.mergeTransparent(testing.allocator, &.{ far_r, near_r }, &.{particle_r});
    defer testing.allocator.free(merged_r);
    try testing.expect(merged_r[0] == .engine and merged_r[0].engine == 0);
    try testing.expect(merged_r[1] == .plugin and merged_r[1].plugin == 0);
    try testing.expect(merged_r[2] == .engine and merged_r[2].engine == 1);
}
