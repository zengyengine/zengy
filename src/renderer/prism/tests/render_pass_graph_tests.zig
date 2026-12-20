//! Prism A07.2 pass-graph tests (`src/renderer/prism/tests/render_pass_graph_tests.zig`): one extraction path shared with
//! the `render.extract` schedule, the built-in pass table checked against the renderer's own compiled order, and the
//! extension lifecycle through `ExtensionRegistry`. Everything here runs headless, without a window or GPU.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const prism = @import("prism");

const extract = prism.extract;
const schedule = prism.extract_schedule;
const pass_kinds = prism.pass_kinds;
const ExtensionRegistry = prism.extensions.ExtensionRegistry;
const ExtractRegistry = extract.ExtractRegistry;
const ExtractState = schedule.ExtractState;
const PassDescriptor = prism.render_graph.PassDescriptor;
const RenderGraph = prism.render_graph.RenderGraph;
const RunReport = prism.render_graph.RunReport;
const PassKind = prism.PassKind;
const ResMut = engine.system_params.ResMut;

const dt: f64 = 1.0 / 60.0;

const WindSettings = struct { direction: f32, strength: f32 };
const WindUniform = struct { direction: f32, strength: f32 };
const Hidden = struct { tag: u32 };
const Other = struct { id: u32 };

fn extractWind(source: *const WindSettings) WindUniform {
    return .{ .direction = source.direction, .strength = source.strength };
}

const WithoutHidden = extract.ComponentExtractor(WindSettings, WindUniform, extractWind, .{ .without = &.{Hidden} });
const WithOther = extract.ComponentExtractor(WindSettings, WindUniform, extractWind, .{ .with = &.{Other} });

/// Every Forward+ feature on, so that `buildDefaultForwardPlusGraph` holds all fourteen renderer passes.
const all_features = prism.ForwardPlusGraphOptions{
    .enable_shadows = true,
    .enable_local_shadows = true,
    .enable_dynamic_gi = true,
    .enable_ssao = true,
    .enable_screen_transport = true,
    .enable_volumetric = true,
    .enable_taa = true,
    .enable_motion_blur = true,
    .enable_depth_of_field = true,
    .enable_auto_exposure = true,
    .enable_bloom = true,
};

fn noopExecute(_: ?*anyopaque, _: *const ExtractRegistry) anyerror!void {}

fn noopHook(_: ?*anyopaque, _: *prism.RenderExtensionContext) anyerror!void {}

fn pass(name: []const u8, owner: u64, inputs: []const []const u8, outputs: []const []const u8) PassDescriptor {
    return .{ .name = name, .owner_id = owner, .inputs = inputs, .outputs = outputs, .execute = noopExecute };
}

fn sameRows(got: []const extract.Row(WindUniform), want: []const extract.Row(WindUniform)) bool {
    if (got.len != want.len) return false;
    for (got, want) |a, b| {
        if (a.entity_guid != b.entity_guid) return false;
        if (a.value.direction != b.value.direction or a.value.strength != b.value.strength) return false;
    }
    return true;
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

fn kindOfName(name: []const u8) ?PassKind {
    for (pass_kinds.table) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.kind;
    }
    return null;
}

/// Checks the compiled node names one by one (`expectEqualSlices` would compare the slice pointers, not the text).
fn expectCompiledNames(graph: *const RenderGraph, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, graph.compiled().len);
    for (expected, graph.compiled()) |name, step| try testing.expectEqualStrings(name, graph.stepName(step));
}

/// Checks that the compiled order is exactly the built-in table, in table order.
fn expectBuiltinOrder(graph: *const RenderGraph) !void {
    try testing.expectEqual(pass_kinds.table.len, graph.compiled().len);
    for (pass_kinds.table, graph.compiled()) |entry, step| try testing.expectEqualStrings(entry.name, graph.stepName(step));
}

/// Pass body of the single-path fixture: compares the lanes it reads with a direct extraction of the same world.
const Compare = struct {
    expected: *const ExtractRegistry,
    runs: usize = 0,
};

fn comparePass(ctx: ?*anyopaque, lanes: *const ExtractRegistry) anyerror!void {
    const compare: *Compare = @ptrCast(@alignCast(ctx.?));
    for ([_][]const u8{ "weather.wind", "weather.other" }) |name| {
        const got = lanes.lane(name) orelse return error.MissingLane;
        const want = compare.expected.lane(name) orelse return error.MissingLane;
        if (!sameRows(got.rows(WindUniform).?, want.rows(WindUniform).?)) return error.LaneMismatch;
    }
    compare.runs += 1;
}

/// App resource that hands the graph to a system of `render.extract`, ordered after the publish system.
const GraphRef = struct {
    graph: *RenderGraph,
    report: RunReport = .{ .epoch = 0 },
};

fn runGraph(ref: ResMut(GraphRef)) anyerror!void {
    ref.get().report = try ref.get().graph.runFrame();
}

test "single extraction path: passes read the lanes render.extract published, equal to a direct extraction of the same world" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try schedule.install(&app, .{});

    const visible = try app.world.spawn();
    try app.world.set(visible, WindSettings, .{ .direction = 1, .strength = 2 });
    try app.world.set(visible, Other, .{ .id = 9 });
    const plain = try app.world.spawn();
    try app.world.set(plain, WindSettings, .{ .direction = 3, .strength = 4 });
    const hidden = try app.world.spawn();
    try app.world.set(hidden, WindSettings, .{ .direction = 5, .strength = 6 });
    try app.world.set(hidden, Hidden, .{ .tag = 1 });
    const unrelated = try app.world.spawn();
    try app.world.set(unrelated, Other, .{ .id = 5 });

    // The old path: these extractors run directly on the same world, which is what `RenderGraph.runFrame` did itself.
    var direct = ExtractRegistry.init(testing.allocator);
    defer direct.deinit();
    try direct.register(WithoutHidden.descriptor("weather.wind", 7));
    try direct.register(WithOther.descriptor("weather.other", 7));
    _ = try direct.extractFrame(&app.world);

    // The new path: the same extractors live in the schedule's registry, and the graph borrows that registry.
    const state = app.resources.get(ExtractState).?;
    var graph = RenderGraph.init(testing.allocator, &state.registry);
    defer graph.deinit();
    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
    try graph.registerExtractor(WithOther.descriptor("weather.other", 7));
    var compare = Compare{ .expected = &direct };
    try graph.registerPass(.{
        .name = "weather.compare",
        .owner_id = 7,
        .inputs = &.{ "weather.wind", "weather.other" },
        .ctx = &compare,
        .execute = comparePass,
    });
    try app.resources.insert(GraphRef, .{ .graph = &graph });
    try app.addTypedSystemToSchedule(id, runGraph, .{ .name = "render.passes", .after = &.{schedule.publish_system_name} });

    try app.tick(dt);
    const frame = app.resources.getConst(GraphRef).?.report;
    try testing.expectEqual(@as(u64, 1), frame.epoch);
    try testing.expectEqual(@as(usize, 1), frame.passes_run);
    try testing.expectEqual(@as(usize, 1), compare.runs);
    // Only render.extract extracted: the graph added no frame of its own.
    try testing.expectEqual(@as(u64, 1), state.registry.published_epoch);
    try testing.expectEqual(@as(usize, 2), state.registry.lane("weather.wind").?.count());
    try testing.expectEqual(@as(usize, 1), state.registry.lane("weather.other").?.count());
}

test "runFrame refuses to run before render.extract has published a frame" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.registerPass(pass("host.base", 0, &.{}, &.{}));
    try testing.expectError(error.NoPublishedFrame, graph.runFrame());
}

test "deinit removes the extractors this graph registered from the borrowed registry and keeps the others" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    try extracts.register(WithOther.descriptor("weather.plain", 0));
    {
        var graph = RenderGraph.init(testing.allocator, &extracts);
        defer graph.deinit();
        try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
        try testing.expectEqual(@as(usize, 2), extracts.count());
    }
    try testing.expectEqual(@as(usize, 1), extracts.count());
    try testing.expect(extracts.lane("weather.plain") != null);
    try testing.expect(extracts.lane("weather.wind") == null);
}

test "every PassKind except custom has one built-in pass, and its declared accesses match the renderer's Forward+ graph" {
    for (std.enums.values(PassKind)) |kind| {
        if (kind == .custom) {
            try testing.expect(pass_kinds.entryFor(kind) == null);
        } else {
            const entry = pass_kinds.entryFor(kind) orelse return error.MissingPassKindMapping;
            try testing.expectEqual(kind, entry.kind);
        }
    }
    try testing.expectEqual(std.enums.values(PassKind).len - 1, pass_kinds.table.len);

    var renderer = try prism.buildDefaultForwardPlusGraph(testing.allocator, all_features);
    defer renderer.deinit();
    try testing.expectEqual(renderer.passes.items.len, pass_kinds.table.len);
    for (renderer.passes.items) |renderer_pass| {
        const entry = pass_kinds.entryFor(renderer_pass.kind) orelse return error.MissingPassKindMapping;
        try testing.expectEqualStrings(entry.name, renderer_pass.name);
        var reads: usize = 0;
        var writes: usize = 0;
        for (renderer_pass.accesses) |access| {
            const resource = renderer.resources.items[access.resource].name;
            if (access.usage != .write) {
                reads += 1;
                try testing.expect(containsName(entry.inputs, resource));
            }
            if (access.usage != .read) {
                writes += 1;
                try testing.expect(containsName(entry.outputs, resource));
            }
        }
        try testing.expectEqual(entry.inputs.len, reads);
        try testing.expectEqual(entry.outputs.len, writes);
    }
}

test "built-in passes compile in the renderer's order, as PassGraph compiles the Forward+ graph and as the PBR dispatch" {
    var renderer = try prism.buildDefaultForwardPlusGraph(testing.allocator, all_features);
    defer renderer.deinit();
    var renderer_schedule = try renderer.compile(testing.allocator);
    defer renderer_schedule.deinit();
    var expected = std.ArrayList(PassKind).empty;
    defer expected.deinit(testing.allocator);
    for (renderer_schedule.order) |index| try expected.append(testing.allocator, renderer.passes.items[index].kind);

    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try pass_kinds.registerBuiltins(&graph);
    var actual = std.ArrayList(PassKind).empty;
    defer actual.deinit(testing.allocator);
    for (graph.compiled()) |step| {
        if (step.kind != .pass) continue;
        try actual.append(testing.allocator, kindOfName(graph.stepName(step)) orelse return error.UnknownBuiltinPass);
    }
    try testing.expectEqualSlices(PassKind, expected.items, actual.items);

    // The PBR renderer (renderer.zig, its PassGraph built by buildPrismRecordedPassGraph) records screen_transport,
    // volumetric and then auto_exposure, and it stops the dispatch loop at the exposure pass. These three keep that order.
    var pbr = std.ArrayList(PassKind).empty;
    defer pbr.deinit(testing.allocator);
    for (actual.items) |kind| switch (kind) {
        .screen_transport, .volumetric, .auto_exposure => try pbr.append(testing.allocator, kind),
        else => {},
    };
    try testing.expectEqualSlices(PassKind, &.{ .screen_transport, .volumetric, .auto_exposure }, pbr.items);
}

test "extension pass validation rejects an unknown resource, a read before write and a duplicate writer" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try pass_kinds.registerBuiltins(&graph);
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);
    try graph.declareResource(.{ .name = "weather.fog", .owner_id = 7 });

    const before = graph.passCount();
    try testing.expectError(error.UnknownResource, ext.registerPass(pass("weather.overlay", 7, &.{"weather.wind"}, &.{"weather.fog"})));
    try testing.expectError(error.ReadBeforeWrite, ext.registerPass(pass("weather.reads_fog", 7, &.{"weather.fog"}, &.{})));
    try testing.expectError(error.DuplicateWriterWithoutOrder, ext.registerPass(pass("weather.second_hdr", 7, &.{}, &.{"hdr_color"})));
    try testing.expectError(error.ProtectedResourceWrite, ext.registerPass(pass("weather.swap", 7, &.{}, &.{"swapchain_color"})));
    try testing.expectEqual(before, graph.passCount());
    try expectBuiltinOrder(&graph);
}

test "extension pass validation rejects a cycle among extension passes and keeps the previous order" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);

    try ext.registerPass(pass("weather.b", 7, &.{}, &.{}));
    var a = pass("weather.a", 7, &.{}, &.{});
    a.after = &.{"weather.b"};
    try ext.registerPass(a);
    // b -> a -> cycle -> b: the new pass must run after a and before b, which already runs before a.
    var cycle = pass("weather.cycle", 7, &.{}, &.{});
    cycle.after = &.{"weather.a"};
    cycle.before = &.{"weather.b"};
    try testing.expectError(error.CyclicPassDependency, ext.registerPass(cycle));
    try testing.expectEqual(@as(usize, 2), graph.passCount());
    try expectCompiledNames(&graph, &.{ "weather.b", "weather.a" });
}

test "an extension pass reads host resources after their writers, and its owner unload restores the built-in graph" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try pass_kinds.registerBuiltins(&graph);
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);
    try graph.declareResource(.{ .name = "weather.fog", .owner_id = 7 });

    try ext.registerPass(pass("weather.fog", 7, &.{"hdr_color"}, &.{"weather.fog"}));
    try testing.expectEqual(pass_kinds.table.len + 1, graph.passCount());
    // Every writer of `hdr_color` runs before the reader, so the extension pass is compiled last.
    try testing.expectEqualStrings("weather.fog", graph.stepName(graph.compiled()[graph.compiled().len - 1]));

    const report = try ext.unloadOwner(7);
    try testing.expectEqual(@as(usize, 1), report.passes.passes);
    try testing.expectEqual(@as(usize, 1), report.passes.resources);
    try expectBuiltinOrder(&graph);
}

test "unloading an extension through the registry removes its passes, extractors and hooks, and is refused while a pass reads their outputs" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);

    try graph.declareResource(.{ .name = "weather.fog", .owner_id = 7 });
    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
    try ext.registerPass(pass("weather.fog_overlay", 7, &.{"weather.wind"}, &.{"weather.fog"}));
    try ext.registerHook(.{ .id = "weather.fog.hook", .owner_id = 7, .point = .after_opaque, .execute = noopHook });
    try graph.declareResource(.{ .name = "post.out", .owner_id = 8 });
    try ext.registerPass(pass("weather.post", 8, &.{"weather.fog"}, &.{"post.out"}));

    try testing.expectError(error.OwnerInUse, ext.unloadOwner(7));
    try testing.expectEqual(@as(usize, 2), graph.passCount());
    try testing.expectEqual(@as(usize, 1), ext.count());
    try testing.expect(extracts.lane("weather.wind") != null);

    const dependent = try ext.unloadOwner(8);
    try testing.expectEqual(@as(usize, 1), dependent.passes.passes);
    try testing.expectEqual(@as(usize, 0), dependent.hooks);

    const owner = try ext.unloadOwner(7);
    try testing.expectEqual(@as(usize, 1), owner.passes.passes);
    try testing.expectEqual(@as(usize, 1), owner.passes.extractors);
    try testing.expectEqual(@as(usize, 1), owner.hooks);
    try testing.expectEqual(@as(usize, 0), ext.count());
    try testing.expect(extracts.lane("weather.wind") == null);
    try testing.expectEqual(@as(usize, 0), graph.passCount());
    try testing.expectError(error.InvalidOwner, ext.unloadOwner(0));
}

test "a failed extension registration leaves the registry, the pass graph and the published lanes unchanged" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const e = try world.spawn();
    try world.set(e, WindSettings, .{ .direction = 1, .strength = 2 });

    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);

    // Registered in the shared registry without a graph resource, the way a schedule plugin registers an extractor.
    try extracts.register(WithOther.descriptor("weather.plain", 0));
    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
    try graph.registerPass(pass("host.present", 0, &.{}, &.{}));
    _ = try extracts.extractFrame(&world);
    try expectCompiledNames(&graph, &.{ "weather.plain", "weather.wind", "host.present" });

    const lanes = extracts.lane("weather.wind").?.rows(WindUniform).?;
    var saved: [4]extract.Row(WindUniform) = undefined;
    const saved_len = lanes.len;
    @memcpy(saved[0..saved_len], lanes);
    const epoch = extracts.published_epoch;
    const passes = graph.passCount();
    const resources = graph.resources.count();
    const extractors = extracts.count();

    // The name is free in the graph but taken in the registry: the resource must be rolled back.
    try testing.expectError(error.DuplicateExtractor, graph.registerExtractor(WithOther.descriptor("weather.plain", 7)));
    try testing.expectError(error.DuplicateResource, graph.registerExtractor(WithOther.descriptor("weather.wind", 7)));
    try testing.expectError(error.InvalidExtractorName, graph.registerExtractor(WithOther.descriptor("", 7)));
    try testing.expectError(error.UnknownResource, ext.registerPass(pass("weather.fog", 7, &.{"weather.none"}, &.{})));
    try testing.expectError(error.InvalidOwner, ext.registerPass(pass("host.bad", 0, &.{}, &.{})));
    try testing.expectError(error.ProtectedResourceWrite, ext.registerPass(pass("weather.dup", 7, &.{}, &.{"weather.wind"})));

    try testing.expectEqual(passes, graph.passCount());
    try testing.expectEqual(resources, graph.resources.count());
    try testing.expectEqual(extractors, extracts.count());
    try testing.expectEqual(epoch, extracts.published_epoch);
    try expectCompiledNames(&graph, &.{ "weather.plain", "weather.wind", "host.present" });
    try testing.expect(sameRows(extracts.lane("weather.wind").?.rows(WindUniform).?, saved[0..saved_len]));

    // The graph still accepts valid work afterwards.
    try ext.registerPass(pass("weather.fog", 7, &.{"weather.wind"}, &.{}));
    try testing.expectEqual(passes + 1, graph.passCount());
}

test "extension registration needs an attached pass graph and never owns host passes" {
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    try ext.registerHook(.{ .id = "host.hook", .owner_id = 0, .point = .before_opaque, .execute = noopHook });
    try testing.expectError(error.PassGraphNotAttached, ext.registerPass(pass("weather.fog", 7, &.{}, &.{})));
    try testing.expectError(error.InvalidOwner, ext.registerPass(pass("host.pass", 0, &.{}, &.{})));
    try testing.expectError(error.InvalidOwner, ext.unloadOwner(0));
    try testing.expectEqual(@as(usize, 1), ext.count());
}

/// Pass body that counts its calls. An orphaned pass must never reach it again.
const RunCounter = struct { runs: usize = 0 };

fn countingExecute(ctx: ?*anyopaque, _: *const ExtractRegistry) anyerror!void {
    const counter: *RunCounter = @ptrCast(@alignCast(ctx.?));
    counter.runs += 1;
}

/// Checks that two graphs compile the same nodes in the same order.
fn expectSameOrder(want: *const RenderGraph, got: *const RenderGraph) !void {
    try testing.expectEqual(want.compiled().len, got.compiled().len);
    for (want.compiled(), got.compiled()) |a, b| try testing.expectEqualStrings(want.stepName(a), got.stepName(b));
}

/// Plugin owner 7 registers the extractor `weather.wind`, the pass `weather.fog_overlay` (reads the lane, writes
/// `weather.fog`) and a hook. Owner 8 registers `post.process`, which reads `weather.fog`. Teardown of owner 7 must keep
/// the overlay and its extractor, because owner 8 still reads what they produce.
fn registerOrphanScenario(graph: *RenderGraph, ext: *ExtensionRegistry, overlay_runs: *RunCounter) !void {
    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
    try graph.declareResource(.{ .name = "weather.fog", .owner_id = 7 });
    var overlay = pass("weather.fog_overlay", 7, &.{"weather.wind"}, &.{"weather.fog"});
    overlay.ctx = overlay_runs;
    overlay.execute = countingExecute;
    try ext.registerPass(overlay);
    try graph.declareResource(.{ .name = "post.out", .owner_id = 8 });
    try ext.registerPass(pass("post.process", 8, &.{"weather.fog"}, &.{"post.out"}));
    try ext.registerHook(.{ .id = "weather.fog.hook", .owner_id = 7, .point = .after_opaque, .execute = noopHook });
}

test "teardown removes a plugin's chain of passes, its extractor, its resources and its hooks, without refusing" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try pass_kinds.registerBuiltins(&graph);
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);

    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
    try graph.declareResource(.{ .name = "weather.fog", .owner_id = 7 });
    try graph.declareResource(.{ .name = "weather.out", .owner_id = 7 });
    try ext.registerPass(pass("weather.fog_overlay", 7, &.{"weather.wind"}, &.{"weather.fog"}));
    try ext.registerPass(pass("weather.tint", 7, &.{"weather.fog"}, &.{"weather.out"}));
    try ext.registerHook(.{ .id = "weather.tint.hook", .owner_id = 7, .point = .before_tonemap, .execute = noopHook });

    const report = try ext.teardownOwner(7);
    try testing.expectEqual(@as(usize, 1), report.hooks);
    try testing.expectEqual(@as(usize, 2), report.passes.passes);
    try testing.expectEqual(@as(usize, 1), report.passes.extractors);
    try testing.expectEqual(@as(usize, 3), report.passes.resources);
    try testing.expectEqual(@as(usize, 0), report.passes.orphaned_passes);
    try testing.expectEqual(@as(usize, 0), report.passes.orphaned_extractors);
    try testing.expectEqual(@as(usize, 0), ext.count());
    try testing.expect(extracts.lane("weather.wind") == null);
    try testing.expect(graph.resources.find("weather.fog") == null);
    try testing.expect(graph.resources.find("weather.out") == null);
    try expectBuiltinOrder(&graph);
}

test "teardown keeps what another owner still reads as orphans, never runs them again, and reports the case" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);
    var runs = RunCounter{};
    try registerOrphanScenario(&graph, &ext, &runs);
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const first = try world.spawn();
    try world.set(first, WindSettings, .{ .direction = 1, .strength = 2 });
    _ = try extracts.extractFrame(&world);

    const report = try ext.teardownOwner(7);
    try testing.expectEqual(@as(usize, 1), report.hooks);
    try testing.expectEqual(@as(usize, 0), report.passes.passes);
    try testing.expectEqual(@as(usize, 0), report.passes.extractors);
    try testing.expectEqual(@as(usize, 0), report.passes.resources);
    try testing.expectEqual(@as(usize, 1), report.passes.orphaned_passes);
    try testing.expectEqual(@as(usize, 1), report.passes.orphaned_extractors);
    try testing.expectEqual(@as(usize, 0), ext.count());
    try testing.expectEqual(@as(usize, 2), graph.passCount());
    try testing.expect(graph.isOrphanedPass("weather.fog_overlay"));
    try testing.expect(!graph.isOrphanedPass("post.process"));
    try testing.expect(extracts.isOrphaned("weather.wind"));
    try testing.expect(graph.resources.find("weather.fog") != null);
    try expectCompiledNames(&graph, &.{ "weather.wind", "weather.fog_overlay", "post.process" });

    // The orphaned extractor republishes its last rows and its callback does not run, so the new entity is not extracted.
    const second = try world.spawn();
    try world.set(second, WindSettings, .{ .direction = 3, .strength = 4 });
    _ = try extracts.extractFrame(&world);
    try testing.expectEqual(@as(usize, 1), extracts.lane("weather.wind").?.count());
    // The orphaned pass is skipped, and the pass of owner 8 still runs.
    const frame = try graph.runFrame();
    try testing.expectEqual(@as(usize, 1), frame.passes_orphaned);
    try testing.expectEqual(@as(usize, 1), frame.passes_run);
    try testing.expectEqual(@as(usize, 0), runs.runs);
}

test "a second teardown changes nothing, and a teardown of the reader sweeps the orphans it kept" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);
    var runs = RunCounter{};
    try registerOrphanScenario(&graph, &ext, &runs);

    _ = try ext.teardownOwner(7);
    const again = try ext.teardownOwner(7);
    try testing.expectEqual(@as(usize, 0), again.hooks);
    try testing.expectEqual(@as(usize, 0), again.passes.passes);
    try testing.expectEqual(@as(usize, 0), again.passes.extractors);
    try testing.expectEqual(@as(usize, 0), again.passes.resources);
    try testing.expectEqual(@as(usize, 0), again.passes.orphaned_passes);
    try testing.expectEqual(@as(usize, 0), again.passes.orphaned_extractors);
    try testing.expectEqual(@as(usize, 2), graph.passCount());
    try expectCompiledNames(&graph, &.{ "weather.wind", "weather.fog_overlay", "post.process" });
    try testing.expect(graph.isOrphanedPass("weather.fog_overlay"));

    // Nothing reads the orphans once owner 8 is gone, so its teardown removes them as well.
    const reader = try ext.teardownOwner(8);
    try testing.expectEqual(@as(usize, 2), reader.passes.passes);
    try testing.expectEqual(@as(usize, 1), reader.passes.extractors);
    try testing.expectEqual(@as(usize, 3), reader.passes.resources);
    try testing.expectEqual(@as(usize, 0), graph.passCount());
    try testing.expectEqual(@as(usize, 0), graph.resources.count());
    try testing.expectEqual(@as(usize, 0), graph.compiled().len);
    try testing.expect(extracts.lane("weather.wind") == null);
    try testing.expectEqual(@as(usize, 0), runs.runs);
}

test "unloading the reader removes the orphans it kept, once nothing refers to them" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);
    var runs = RunCounter{};
    try registerOrphanScenario(&graph, &ext, &runs);

    _ = try ext.teardownOwner(7);
    const swept = try ext.unloadOwner(8);
    try testing.expectEqual(@as(usize, 2), swept.passes.passes);
    try testing.expectEqual(@as(usize, 1), swept.passes.extractors);
    try testing.expectEqual(@as(usize, 3), swept.passes.resources);
    try testing.expectEqual(@as(usize, 0), graph.passCount());
    try testing.expectEqual(@as(usize, 0), graph.resources.count());
    try testing.expect(extracts.lane("weather.wind") == null);
}

test "the compiled order after a teardown equals the order of the remaining passes" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try pass_kinds.registerBuiltins(&graph);
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);
    var runs = RunCounter{};
    try registerOrphanScenario(&graph, &ext, &runs);
    // Owner 7 also has a pass that nothing reads: its teardown removes it, and the rest keeps its order.
    try ext.registerPass(pass("weather.haze", 7, &.{"hdr_color"}, &.{}));

    const report = try ext.teardownOwner(7);
    try testing.expectEqual(@as(usize, 1), report.passes.passes);
    try testing.expectEqual(@as(usize, 1), report.passes.orphaned_passes);
    try testing.expectEqual(@as(usize, 1), report.passes.orphaned_extractors);

    // The reference graph holds the same remaining nodes, registered in a different order.
    var reference_extracts = ExtractRegistry.init(testing.allocator);
    defer reference_extracts.deinit();
    var reference = RenderGraph.init(testing.allocator, &reference_extracts);
    defer reference.deinit();
    try pass_kinds.registerBuiltins(&reference);
    try reference.registerExtractor(WithoutHidden.descriptor("weather.wind", 0));
    try reference.declareResource(.{ .name = "weather.fog" });
    try reference.declareResource(.{ .name = "post.out" });
    try reference.registerPass(pass("weather.fog_overlay", 0, &.{"weather.wind"}, &.{"weather.fog"}));
    try reference.registerPass(pass("post.process", 0, &.{"weather.fog"}, &.{"post.out"}));
    try expectSameOrder(&reference, &graph);
    try testing.expectEqual(pass_kinds.table.len + 2, graph.passCount());
}

test "a teardown that runs out of memory leaves the graph unchanged, and the owner's nodes never run again" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(failing.allocator(), &extracts);
    defer graph.deinit();
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);
    var runs = RunCounter{};
    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
    var overlay = pass("weather.fog_overlay", 7, &.{"weather.wind"}, &.{});
    overlay.ctx = &runs;
    overlay.execute = countingExecute;
    try ext.registerPass(overlay);
    try ext.registerHook(.{ .id = "weather.hook", .owner_id = 7, .point = .after_opaque, .execute = noopHook });

    // The next allocation of the graph fails, so the teardown cannot plan its removal.
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, ext.teardownOwner(7));
    // The hooks are gone, the graph is intact, and its nodes of the owner are orphaned, so nothing of the owner runs.
    try testing.expectEqual(@as(usize, 0), ext.count());
    try testing.expectEqual(@as(usize, 1), graph.passCount());
    try expectCompiledNames(&graph, &.{ "weather.wind", "weather.fog_overlay" });
    try testing.expect(graph.isOrphanedPass("weather.fog_overlay"));
    try testing.expect(extracts.isOrphaned("weather.wind"));
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    _ = try extracts.extractFrame(&world);
    const frame = try graph.runFrame();
    try testing.expectEqual(@as(usize, 1), frame.passes_orphaned);
    try testing.expectEqual(@as(usize, 0), runs.runs);

    // With memory available again, a retry removes the owner's nodes, because nothing reads them.
    failing.fail_index = std.math.maxInt(usize);
    const retry = try ext.teardownOwner(7);
    try testing.expectEqual(@as(usize, 1), retry.passes.passes);
    try testing.expectEqual(@as(usize, 1), retry.passes.extractors);
    try testing.expectEqual(@as(usize, 0), graph.passCount());
    try testing.expectEqual(@as(usize, 0), graph.compiled().len);
}

test "teardown without an attached graph removes the hooks, and host owners are refused" {
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    try ext.registerHook(.{ .id = "weather.hook", .owner_id = 7, .point = .before_opaque, .execute = noopHook });
    const report = try ext.teardownOwner(7);
    try testing.expectEqual(@as(usize, 1), report.hooks);
    try testing.expectEqual(@as(usize, 0), report.passes.passes);
    try testing.expectEqual(@as(usize, 0), (try ext.teardownOwner(7)).hooks);
    try testing.expectError(error.InvalidOwner, ext.teardownOwner(0));
}

/// Owner id of `RenderHookPlugin`, captured during its build because the App reports it only then.
var hook_plugin_owner: u64 = 0;

const RenderHookPlugin = struct {
    pub const id = "tests.render_hook_teardown";
    pub fn build(app: *engine.App) !void {
        hook_plugin_owner = try app.requirePluginRegistrationOwner();
        // `owner_id` is overwritten by `registerPluginHook` with the plugin owner.
        try prism.registerPluginHook(app, .{
            .id = "tests.render_hook_teardown.hook",
            .owner_id = 0,
            .point = .after_opaque,
            .execute = noopHook,
        });
    }
};

test "shutdown tears down a plugin's render hook and keeps its pass that another owner reads, with a warning" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prism.module());
    try app.addPlugin(RenderHookPlugin);
    try app.initialize();
    const svc = app.resources.get(prism.PrismService).?;
    try testing.expectEqual(@as(usize, 1), svc.extensions.count());

    svc.extensions.attachPasses(&graph);
    try graph.declareResource(.{ .name = "tests.plugin.out", .owner_id = hook_plugin_owner });
    try svc.extensions.registerPass(pass("tests.plugin.pass", hook_plugin_owner, &.{}, &.{"tests.plugin.out"}));
    try graph.declareResource(.{ .name = "tests.reader.out", .owner_id = 9 });
    try svc.extensions.registerPass(pass("tests.reader", 9, &.{"tests.plugin.out"}, &.{"tests.reader.out"}));

    // Shutdown runs the plugin cleanup first and destroys the service afterwards, so `svc` must not be read past this call.
    app.shutdown();
    try testing.expect(graph.isOrphanedPass("tests.plugin.pass"));
    try testing.expectEqual(@as(usize, 2), graph.passCount());

    var warned = false;
    var index: usize = 0;
    while (app.diagnostics.get(index)) |record| : (index += 1) {
        if (std.mem.eql(u8, record.subsystem, "render.extension") and record.level == .warn) warned = true;
    }
    try testing.expect(warned);
}

/// Owner id of `BuiltinReaderPlugin`, captured during its build because the App reports it only then.
var builtin_reader_owner: u64 = 0;

/// Plugin with a render hook, so that its unload runs the pass graph cleanup for its owner.
const BuiltinReaderPlugin = struct {
    pub const id = "tests.render_builtin_reader";
    pub fn build(app: *engine.App) !void {
        builtin_reader_owner = try app.requirePluginRegistrationOwner();
        try prism.registerPluginHook(app, .{
            .id = "tests.builtin_reader.hook",
            .owner_id = 0,
            .point = .after_opaque,
            .execute = noopHook,
        });
    }
};

/// Returns the position of the pass named `name` in the compiled order.
fn compiledPosition(graph: *const RenderGraph, name: []const u8) !usize {
    for (graph.compiled(), 0..) |step, index| {
        if (std.mem.eql(u8, graph.stepName(step), name)) return index;
    }
    return error.MissingCompiledPass;
}

test "built-in passes are attached when the service starts, and a plugin teardown never removes them" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    // The App has no render.extract schedule, so the service installs the default one when it starts.
    try app.registerModule(prism.module());
    try app.addPlugin(BuiltinReaderPlugin);
    try app.initialize();

    const state = app.resources.get(ExtractState).?;
    const svc = app.resources.get(prism.PrismService).?;
    try testing.expect(svc.extensions.passes == &state.graph);
    try expectBuiltinOrder(&state.graph);
    try testing.expectEqual(@as(usize, 1), svc.extensions.count());

    // The plugin reads a built-in output, so its pass is validated against the built-in graph and joins the order.
    try svc.extensions.registerPass(pass("tests.builtin_reader", builtin_reader_owner, &.{"hdr_color"}, &.{}));
    try testing.expectEqual(pass_kinds.table.len + 1, state.graph.passCount());

    // The service is gone after shutdown, so `svc` must not be read past this call. The graph belongs to the schedule.
    app.shutdown();
    // The plugin's pass is gone. Owner 0 is not touched: every built-in pass remains, in table order, unorphaned.
    try testing.expectEqual(pass_kinds.table.len, state.graph.passCount());
    try expectBuiltinOrder(&state.graph);
    for (pass_kinds.table) |entry| try testing.expect(!state.graph.isOrphanedPass(entry.name));
}

test "a plugin pass that reads a built-in output is validated against the built-in graph, and unknown names fail" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prism.module());
    try app.initialize();

    const state = app.resources.get(ExtractState).?;
    const svc = app.resources.get(prism.PrismService).?;
    const graph = &state.graph;

    // A read of a built-in output is accepted and runs after every built-in pass that writes it.
    try svc.extensions.registerPass(pass("weather.tonemap_probe", 9, &.{"hdr_color"}, &.{}));
    const probe = try compiledPosition(graph, "weather.tonemap_probe");
    for (pass_kinds.table) |entry| {
        if (containsName(entry.outputs, "hdr_color")) try testing.expect(try compiledPosition(graph, entry.name) < probe);
    }

    // Ordering against a built-in pass name is validated as well.
    var ordered = pass("weather.after_forward", 9, &.{}, &.{});
    ordered.after = &.{"Forward+"};
    try svc.extensions.registerPass(ordered);
    try testing.expect(try compiledPosition(graph, "weather.after_forward") > try compiledPosition(graph, "Forward+"));

    // Unknown names and conflicts with the built-in graph are rejected, and the graph keeps its passes.
    const before = graph.passCount();
    try testing.expectError(error.UnknownResource, svc.extensions.registerPass(pass("weather.bad_read", 9, &.{"no_such_output"}, &.{})));
    var unknown_after = pass("weather.bad_after", 9, &.{}, &.{});
    unknown_after.after = &.{"No Such Pass"};
    try testing.expectError(error.UnknownPass, svc.extensions.registerPass(unknown_after));
    try testing.expectError(error.ProtectedResourceWrite, svc.extensions.registerPass(pass("weather.swap", 9, &.{}, &.{"swapchain_color"})));
    try testing.expectError(error.DuplicateWriterWithoutOrder, svc.extensions.registerPass(pass("weather.second_hdr", 9, &.{}, &.{"hdr_color"})));
    try testing.expectError(error.InvalidOwner, svc.extensions.registerPass(pass("weather.host", 0, &.{"hdr_color"}, &.{})));
    try testing.expectEqual(before, graph.passCount());
    for (pass_kinds.table) |entry| try testing.expect(!graph.isOrphanedPass(entry.name));
}

/// Access table of the PBR recorder before A07.2, kept here as the reference for its order and accesses. Resource 0 was
/// `pbr_scene_color` and resource 1 was `pbr_exposure`; the render resource table names them `hdr_color` and `exposure`.
const legacy_screen_access = [_]prism.pass_graph.PassResourceAccess{.{ .resource = 0, .usage = .read_write }};
const legacy_volumetric_access = [_]prism.pass_graph.PassResourceAccess{.{ .resource = 0, .usage = .read_write }};
const legacy_exposure_access = [_]prism.pass_graph.PassResourceAccess{
    .{ .resource = 0, .usage = .read },
    .{ .resource = 1, .usage = .write, .load_op = .clear },
};

/// Builds the PBR recorder's graph as it was before A07.2, with the same feature flags.
fn legacyPbrGraph(allocator: std.mem.Allocator, screen: bool, volumetric: bool, auto_exposure: bool) !prism.PassGraph {
    var graph = prism.PassGraph.init(allocator);
    errdefer graph.deinit();
    _ = try graph.declareResource(.{ .name = "pbr_scene_color", .external_initial_state = true });
    _ = try graph.declareResource(.{ .name = "pbr_exposure" });
    if (screen) _ = try graph.addPass(.{ .name = "Screen Transport", .kind = .screen_transport, .accesses = &legacy_screen_access });
    if (volumetric) _ = try graph.addPass(.{ .name = "Volumetric", .kind = .volumetric, .accesses = &legacy_volumetric_access });
    if (auto_exposure) _ = try graph.addPass(.{ .name = "Auto Exposure", .kind = .auto_exposure, .accesses = &legacy_exposure_access });
    return graph;
}

/// Maps a resource name of the legacy PBR graph to its name in the render resource table (the A07.2 rename).
fn renderResourceName(legacy: []const u8) []const u8 {
    if (std.mem.eql(u8, legacy, "pbr_scene_color")) return "hdr_color";
    if (std.mem.eql(u8, legacy, "pbr_exposure")) return "exposure";
    return legacy;
}

/// Appends the kinds of the three PBR recorder passes, in the compiled order of the PBR graph that `graph` builds with
/// every flag on.
fn compiledPbrKinds(allocator: std.mem.Allocator, graph: *const RenderGraph, out: *std.ArrayList(PassKind)) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const kinds = [_]PassKind{ .screen_transport, .volumetric, .auto_exposure };
    var built = try pass_kinds.buildPassGraph(allocator, arena.allocator(), graph, &kinds);
    defer built.deinit();
    var compiled_order = try built.compile(allocator);
    defer compiled_order.deinit();
    for (compiled_order.order) |index| try out.append(allocator, built.passes.items[index].kind);
}

/// Checks that every built-in pass of the table is compiled, in table order. Extension nodes may sit between them.
fn expectBuiltinSubsequence(graph: *const RenderGraph) !void {
    var previous: usize = 0;
    for (pass_kinds.table, 0..) |entry, i| {
        const at = try compiledPosition(graph, entry.name);
        if (i > 0) try testing.expect(at > previous);
        previous = at;
    }
}

test "the PBR frame graph runs its passes in the recorder's dispatch order, with the accesses of the table it replaced" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var render = RenderGraph.init(testing.allocator, &extracts);
    defer render.deinit();
    try pass_kinds.registerBuiltins(&render);

    for (0..8) |mask| {
        const screen = (mask & 1) != 0;
        const volumetric = (mask & 2) != 0;
        const auto_exposure = (mask & 4) != 0;

        // The dispatch order of renderer.zig: screen transport, volumetric, then auto exposure after the temporal passes.
        var want: [3]PassKind = undefined;
        var want_len: usize = 0;
        if (screen) {
            want[want_len] = .screen_transport;
            want_len += 1;
        }
        if (volumetric) {
            want[want_len] = .volumetric;
            want_len += 1;
        }
        if (auto_exposure) {
            want[want_len] = .auto_exposure;
            want_len += 1;
        }
        if (mask == 7) try testing.expectEqualSlices(PassKind, &.{ .screen_transport, .volumetric, .auto_exposure }, want[0..want_len]);

        // The request is given in reverse. The builder adds passes in the compiled order of `render`, not in request order,
        // and PassGraph.compile keeps that insertion order, so the recorder's dispatch order is the RenderGraph order.
        var request: [3]PassKind = undefined;
        for (want[0..want_len], 0..) |kind, i| request[want_len - 1 - i] = kind;

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var built = try pass_kinds.buildPassGraph(testing.allocator, arena.allocator(), &render, request[0..want_len]);
        defer built.deinit();
        try testing.expectEqual(want_len, built.passes.items.len);
        for (built.passes.items, 0..) |pass_desc, i| try testing.expectEqual(want[i], pass_desc.kind);
        var built_schedule = try built.compile(testing.allocator);
        defer built_schedule.deinit();

        var legacy = try legacyPbrGraph(testing.allocator, screen, volumetric, auto_exposure);
        defer legacy.deinit();
        var legacy_schedule = try legacy.compile(testing.allocator);
        defer legacy_schedule.deinit();

        try testing.expectEqual(want_len, built_schedule.order.len);
        for (built_schedule.order, 0..) |index, i| try testing.expectEqual(i, index);
        try testing.expectEqual(legacy_schedule.order.len, built_schedule.order.len);
        for (legacy_schedule.order, built_schedule.order, 0..) |legacy_index, built_index, step| {
            const expected = legacy.passes.items[legacy_index];
            const actual = built.passes.items[built_index];
            try testing.expectEqual(want[step], actual.kind);
            try testing.expectEqual(expected.kind, actual.kind);
            try testing.expectEqualStrings(expected.name, actual.name);
            try testing.expectEqual(expected.accesses.len, actual.accesses.len);
            for (expected.accesses, actual.accesses) |want_access, got_access| {
                try testing.expectEqual(want_access.usage, got_access.usage);
                try testing.expectEqualStrings(
                    renderResourceName(legacy.resources.items[want_access.resource].name),
                    built.resources.items[got_access.resource].name,
                );
            }
        }
        for (legacy.resources.items) |legacy_desc| {
            for (built.resources.items) |desc| {
                if (!std.mem.eql(u8, renderResourceName(legacy_desc.name), desc.name)) continue;
                try testing.expectEqual(legacy_desc.external_initial_state, desc.external_initial_state);
            }
        }
    }
}

test "the PBR frame graph is refused when its RenderGraph lacks the built-in pass of a recorded kind" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var render = RenderGraph.init(testing.allocator, &extracts);
    defer render.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.MissingBuiltinPass, pass_kinds.buildPassGraph(testing.allocator, arena.allocator(), &render, &.{.screen_transport}));
    try pass_kinds.registerBuiltins(&render);
    try testing.expectError(error.MissingBuiltinPass, pass_kinds.buildPassGraph(testing.allocator, arena.allocator(), &render, &.{.custom}));
}

test "an extension pass that reads a PBR output is validated against the built-in graph: the render names pass, the former PBR names are unknown" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try pass_kinds.registerBuiltins(&graph);
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);

    try ext.registerPass(pass("weather.exposure_probe", 7, &.{"exposure"}, &.{}));
    try testing.expect(try compiledPosition(&graph, "weather.exposure_probe") > try compiledPosition(&graph, "Auto Exposure"));
    try ext.registerPass(pass("weather.scene_probe", 7, &.{"hdr_color"}, &.{}));
    // Every writer of hdr_color precedes the reader, and the last one in the chain is Depth of Field.
    try testing.expect(try compiledPosition(&graph, "weather.scene_probe") > try compiledPosition(&graph, "Depth of Field"));

    const before = graph.passCount();
    try testing.expectError(error.UnknownResource, ext.registerPass(pass("weather.old_exposure", 7, &.{"pbr_exposure"}, &.{})));
    try testing.expectError(error.UnknownResource, ext.registerPass(pass("weather.old_scene", 7, &.{"pbr_scene_color"}, &.{})));
    try testing.expectError(error.DuplicateWriterWithoutOrder, ext.registerPass(pass("weather.second_exposure", 7, &.{}, &.{"exposure"})));
    try testing.expectEqual(before, graph.passCount());
    try expectBuiltinSubsequence(&graph);
}

test "an extension that reads PBR outputs cannot be unloaded while a pass reads its own output, and unloads after that reader" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try pass_kinds.registerBuiltins(&graph);
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);

    try graph.declareResource(.{ .name = "weather.tint", .owner_id = 7 });
    try ext.registerPass(pass("weather.tint_pass", 7, &.{ "hdr_color", "exposure" }, &.{"weather.tint"}));
    try graph.declareResource(.{ .name = "post.tint", .owner_id = 8 });
    try ext.registerPass(pass("weather.tint_reader", 8, &.{"weather.tint"}, &.{"post.tint"}));

    try testing.expectError(error.OwnerInUse, ext.unloadOwner(7));
    try testing.expectEqual(pass_kinds.table.len + 2, graph.passCount());
    try expectBuiltinSubsequence(&graph);

    _ = try ext.unloadOwner(8);
    const producer = try ext.unloadOwner(7);
    try testing.expectEqual(@as(usize, 1), producer.passes.passes);
    try testing.expectEqual(@as(usize, 1), producer.passes.resources);
    try expectBuiltinOrder(&graph);
}

test "plugin teardown never removes or orphans the PBR built-ins, and the PBR frame keeps its compiled order" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try pass_kinds.registerBuiltins(&graph);
    var ext = ExtensionRegistry.init(testing.allocator);
    defer ext.deinit();
    ext.attachPasses(&graph);

    var before: std.ArrayList(PassKind) = .empty;
    defer before.deinit(testing.allocator);
    try compiledPbrKinds(testing.allocator, &graph, &before);
    try testing.expectEqualSlices(PassKind, &.{ .screen_transport, .volumetric, .auto_exposure }, before.items);

    try graph.declareResource(.{ .name = "weather.grade", .owner_id = 7 });
    try ext.registerPass(pass("weather.grade_pass", 7, &.{ "hdr_color", "exposure" }, &.{"weather.grade"}));
    const report = try ext.teardownOwner(7);
    try testing.expectEqual(@as(usize, 1), report.passes.passes);
    try testing.expectEqual(@as(usize, 0), report.passes.orphaned_passes);
    try testing.expectError(error.InvalidOwner, ext.teardownOwner(0));
    try testing.expectError(error.InvalidOwner, ext.unloadOwner(0));
    try expectBuiltinOrder(&graph);
    for (pass_kinds.table) |entry| try testing.expect(!graph.isOrphanedPass(entry.name));

    var after: std.ArrayList(PassKind) = .empty;
    defer after.deinit(testing.allocator);
    try compiledPbrKinds(testing.allocator, &graph, &after);
    try testing.expectEqualSlices(PassKind, before.items, after.items);
}
