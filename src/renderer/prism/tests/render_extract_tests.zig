//! Prism A07 headless tests (`src/renderer/prism/tests/render_extract_tests.zig`): generic extraction (A07.1) and the
//! pass graph with owner-scoped extension lifecycle (A07.2). Everything here runs without a GPU.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const prism = @import("prism");

const extract = prism.extract;
const RenderGraph = prism.render_graph.RenderGraph;
const PassDescriptor = prism.render_graph.PassDescriptor;
const ExtractRegistry = extract.ExtractRegistry;

const WindSettings = struct { direction: f32, strength: f32 };
const WindUniform = struct { direction: f32, strength: f32 };
const Hidden = struct { tag: u32 };
const Other = struct { id: u32 };

fn extractWind(source: *const WindSettings) WindUniform {
    return .{ .direction = source.direction, .strength = source.strength };
}

const WithoutHidden = extract.ComponentExtractor(WindSettings, WindUniform, extractWind, .{ .without = &.{Hidden} });
const WithOther = extract.ComponentExtractor(WindSettings, WindUniform, extractWind, .{ .with = &.{Other} });

fn newWorld() engine.World {
    return engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
}

test "component extraction copies only the selected component and honours the filter" {
    var world = newWorld();
    defer world.deinit();
    const visible = try world.spawn();
    try world.set(visible, WindSettings, .{ .direction = 1, .strength = 2 });
    try world.set(visible, Other, .{ .id = 9 });
    const hidden = try world.spawn();
    try world.set(hidden, WindSettings, .{ .direction = 3, .strength = 4 });
    try world.set(hidden, Hidden, .{ .tag = 1 });
    const unrelated = try world.spawn();
    try world.set(unrelated, Other, .{ .id = 5 });

    var registry = ExtractRegistry.init(testing.allocator);
    defer registry.deinit();
    try registry.register(WithoutHidden.descriptor("weather.wind", 7));
    try registry.register(WithOther.descriptor("weather.wind.other", 7));
    const report = try registry.extractFrame(&world);
    try testing.expectEqual(@as(u64, 1), report.epoch);
    try testing.expectEqual(@as(usize, 0), report.stale_lanes);

    const rows = registry.lane("weather.wind").?.rows(WindUniform).?;
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(world.getGuid(visible).?, rows[0].entity_guid);
    try testing.expectEqual(@as(f32, 1), rows[0].value.direction);
    try testing.expectEqual(@as(f32, 2), rows[0].value.strength);

    const with_other = registry.lane("weather.wind.other").?.rows(WindUniform).?;
    try testing.expectEqual(@as(usize, 1), with_other.len);
    try testing.expectEqual(world.getGuid(visible).?, with_other[0].entity_guid);

    // Extraction only reads: the source component of the filtered entity is unchanged.
    try testing.expectEqual(@as(f32, 3), world.getConst(hidden, WindSettings).?.direction);
}

test "published rows are sorted by entity GUID whatever the storage order" {
    var world = newWorld();
    defer world.deinit();
    const a = try world.spawn();
    try world.set(a, WindSettings, .{ .direction = 1, .strength = 1 });
    const b = try world.spawn();
    try world.set(b, WindSettings, .{ .direction = 2, .strength = 2 });
    const c = try world.spawn();
    try world.set(c, WindSettings, .{ .direction = 3, .strength = 3 });

    var registry = ExtractRegistry.init(testing.allocator);
    defer registry.deinit();
    try registry.register(WithoutHidden.descriptor("weather.wind", 0));
    _ = try registry.extractFrame(&world);
    var first: [3]f32 = undefined;
    for (registry.lane("weather.wind").?.rows(WindUniform).?, 0..) |row, i| first[i] = row.value.direction;
    try testing.expectEqualSlices(f32, &.{ 1, 2, 3 }, &first);

    // Despawning `a` moves the last stored component into its slot, so the storage order changes.
    try testing.expect(try world.despawn(a));
    const pool = world.pools.get(engine.World.comptimeTypeId(WindSettings)).?;
    try testing.expectEqual(c.toU64(), pool.dense_entities.items[0].toU64());

    _ = try registry.extractFrame(&world);
    const rows = registry.lane("weather.wind").?.rows(WindUniform).?;
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(world.getGuid(b).?, rows[0].entity_guid);
    try testing.expectEqual(world.getGuid(c).?, rows[1].entity_guid);
    try testing.expectEqual(@as(f32, 2), rows[0].value.direction);
    try testing.expectEqual(@as(f32, 3), rows[1].value.direction);
}

test "steady-state extraction allocates nothing once both lane buffers have grown" {
    var world = newWorld();
    defer world.deinit();
    for (0..64) |i| {
        const e = try world.spawn();
        try world.set(e, WindSettings, .{ .direction = @floatFromInt(i), .strength = 1 });
    }

    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var registry = ExtractRegistry.init(counting.allocator());
    defer registry.deinit();
    try registry.register(WithoutHidden.descriptor("weather.wind", 0));

    // Two frames: the back buffer grows on the first, the buffer that becomes back on the second.
    _ = try registry.extractFrame(&world);
    _ = try registry.extractFrame(&world);
    const allocations_after_warmup = counting.allocations;
    for (0..4) |_| _ = try registry.extractFrame(&world);
    try testing.expectEqual(allocations_after_warmup, counting.allocations);
    try testing.expectEqual(@as(usize, 64), registry.lane("weather.wind").?.count());
}

const Flaky = struct { fail: bool = false, value: u32 = 1 };

fn flakyRun(ctx: ?*anyopaque, context: *extract.ExtractionContext) anyerror!void {
    const state: *const Flaky = @ptrCast(@alignCast(ctx.?));
    if (state.fail) return error.InjectedFailure;
    try context.emit(u32, 1, state.value);
}

test "keep_previous keeps the last rows and fail_frame aborts without publishing" {
    var world = newWorld();
    defer world.deinit();
    var state = Flaky{ .value = 10 };

    var keeping = ExtractRegistry.init(testing.allocator);
    defer keeping.deinit();
    try keeping.register(.{ .name = "flaky.keep", .owner_id = 3, .failure = .keep_previous, .lane = extract.laneOps(u32), .ctx = &state, .run = flakyRun });
    const first = try keeping.extractFrame(&world);
    try testing.expectEqual(@as(u64, 1), first.epoch);

    state.value = 20;
    state.fail = true;
    const second = try keeping.extractFrame(&world);
    try testing.expectEqual(@as(u64, 2), second.epoch);
    try testing.expectEqual(@as(usize, 1), second.stale_lanes);
    try testing.expectEqual(@as(u32, 10), keeping.lane("flaky.keep").?.rows(u32).?[0].value);

    var strict = ExtractRegistry.init(testing.allocator);
    defer strict.deinit();
    state.fail = false;
    state.value = 10;
    try strict.register(.{ .name = "flaky.strict", .lane = extract.laneOps(u32), .ctx = &state, .run = flakyRun });
    _ = try strict.extractFrame(&world);
    state.fail = true;
    try testing.expectError(error.InjectedFailure, strict.extractFrame(&world));
    try testing.expectEqual(@as(u64, 1), strict.published_epoch);
    try testing.expectEqual(@as(u32, 10), strict.lane("flaky.strict").?.rows(u32).?[0].value);
}

test "extractor registration validates names and rejects duplicates without changing the registry" {
    var registry = ExtractRegistry.init(testing.allocator);
    defer registry.deinit();
    try testing.expectError(error.InvalidExtractorName, registry.register(WithoutHidden.descriptor("", 0)));
    try registry.register(WithoutHidden.descriptor("weather.wind", 0));
    try testing.expectError(error.DuplicateExtractor, registry.register(WithOther.descriptor("weather.wind", 1)));
    try testing.expectEqual(@as(usize, 1), registry.count());
    // Owner removal is not a registry operation any more: plugin teardown goes through the pass graph.
    try testing.expect(!registry.unregisterName("weather.none"));
    try testing.expect(registry.unregisterName("weather.wind"));
    try testing.expect(registry.lane("weather.wind") == null);
}

// Pass graph helpers. Pass bodies do nothing unless a test sets one up.

fn noopExecute(_: ?*anyopaque, _: *const ExtractRegistry) anyerror!void {}

fn pass(name: []const u8, owner: u64, inputs: []const []const u8, outputs: []const []const u8) PassDescriptor {
    return .{ .name = name, .owner_id = owner, .inputs = inputs, .outputs = outputs, .execute = noopExecute };
}

/// Checks the compiled node names one by one (`expectEqualSlices` would compare the slice pointers, not the text).
fn expectOrder(graph: *const RenderGraph, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, graph.compiled().len);
    for (expected, graph.compiled()) |name, step| try testing.expectEqualStrings(name, graph.stepName(step));
}

test "pass graph rejects an unknown input and leaves the graph unchanged" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.declareResource(.{ .name = "fog.out" });
    try testing.expectError(error.UnknownResource, graph.registerPass(pass("fog", 0, &.{"weather.wind"}, &.{"fog.out"})));
    try testing.expectError(error.UnknownResource, graph.registerPass(pass("fog", 0, &.{}, &.{"not.declared"})));
    try testing.expectEqual(@as(usize, 0), graph.passCount());
}

test "pass graph rejects a read that must come before every writer" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.declareResource(.{ .name = "data" });
    try graph.declareResource(.{ .name = "orphan" });
    try graph.registerPass(pass("writer", 0, &.{}, &.{"data"}));

    var reader = pass("reader", 0, &.{"data"}, &.{});
    reader.before = &.{"writer"};
    try testing.expectError(error.ReadBeforeWrite, graph.registerPass(reader));
    try testing.expectError(error.ReadBeforeWrite, graph.registerPass(pass("reads_orphan", 0, &.{"orphan"}, &.{})));
    try testing.expectEqual(@as(usize, 1), graph.passCount());
}

test "pass graph rejects a cycle and keeps the previous valid order" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.registerPass(pass("a", 0, &.{}, &.{}));
    var b = pass("b", 0, &.{}, &.{});
    b.after = &.{"a"};
    try graph.registerPass(b);

    var c = pass("c", 0, &.{}, &.{});
    c.after = &.{"b"};
    c.before = &.{"a"};
    try testing.expectError(error.CyclicPassDependency, graph.registerPass(c));
    try testing.expectEqual(@as(usize, 2), graph.passCount());
    try expectOrder(&graph, &.{ "a", "b" });
}

test "pass graph rejects a second writer without an order and accepts an ordered one" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.declareResource(.{ .name = "shared" });
    try graph.registerPass(pass("first", 0, &.{}, &.{"shared"}));
    try testing.expectError(error.DuplicateWriterWithoutOrder, graph.registerPass(pass("second", 0, &.{}, &.{"shared"})));
    try testing.expectEqual(@as(usize, 1), graph.passCount());

    var third = pass("third", 0, &.{}, &.{"shared"});
    third.after = &.{"first"};
    try graph.registerPass(third);
    try expectOrder(&graph, &.{ "first", "third" });
}

test "compiled order is deterministic and independent of registration order" {
    var forward_extracts = ExtractRegistry.init(testing.allocator);
    defer forward_extracts.deinit();
    var forward = RenderGraph.init(testing.allocator, &forward_extracts);
    defer forward.deinit();
    var backward_extracts = ExtractRegistry.init(testing.allocator);
    defer backward_extracts.deinit();
    var backward = RenderGraph.init(testing.allocator, &backward_extracts);
    defer backward.deinit();
    const names = [_][]const u8{ "c.pass", "a.pass", "b.pass" };

    for (names) |name| try forward.registerPass(pass(name, 0, &.{}, &.{}));
    var i: usize = names.len;
    while (i > 0) {
        i -= 1;
        try backward.registerPass(pass(names[i], 0, &.{}, &.{}));
    }
    try expectOrder(&forward, &.{ "a.pass", "b.pass", "c.pass" });
    try expectOrder(&backward, &.{ "a.pass", "b.pass", "c.pass" });
}

test "extractors run before passes and passes read their published lanes" {
    var world = newWorld();
    defer world.deinit();
    const e = try world.spawn();
    try world.set(e, WindSettings, .{ .direction = 1, .strength = 2 });

    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
    var probe = FogProbe{};
    var fog = pass("weather.fog", 7, &.{"weather.wind"}, &.{});
    fog.ctx = &probe;
    fog.execute = fogExecute;
    try graph.registerPass(fog);

    // The render.extract schedule publishes the frame. The graph only reads what was published.
    _ = try extracts.extractFrame(&world);
    const report = try graph.runFrame();
    try testing.expectEqual(@as(u64, 1), report.epoch);
    try testing.expectEqual(@as(usize, 1), report.passes_run);
    try testing.expectEqual(@as(usize, 1), probe.rows);
    try testing.expectEqual(prism.render_graph.Step.Kind.extract, graph.compiled()[0].kind);
}

const FogProbe = struct { rows: usize = 0, fail: bool = false };

fn fogExecute(ctx: ?*anyopaque, lanes: *const ExtractRegistry) anyerror!void {
    const probe: *FogProbe = @ptrCast(@alignCast(ctx.?));
    if (probe.fail) return error.InjectedFailure;
    probe.rows = lanes.lane("weather.wind").?.count();
}

test "owner unload removes its passes, extractors and resources, and is refused while another pass depends on them" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.declareResource(.{ .name = "scene.color", .kind = .host });
    try graph.declareResource(.{ .name = "fog.out", .owner_id = 7 });
    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
    try graph.registerPass(pass("weather.fog", 7, &.{"weather.wind"}, &.{"fog.out"}));
    try graph.declareResource(.{ .name = "post.out", .owner_id = 8 });
    try graph.registerPass(pass("post.process", 8, &.{"fog.out"}, &.{"post.out"}));

    try testing.expectError(error.OwnerInUse, graph.unloadOwner(7));
    try testing.expectEqual(@as(usize, 2), graph.passCount());
    try testing.expectEqual(@as(usize, 1), extracts.count());
    try testing.expect(extracts.lane("weather.wind") != null);

    const post = try graph.unloadOwner(8);
    try testing.expectEqual(@as(usize, 1), post.passes);
    try testing.expectEqual(@as(usize, 1), post.resources);

    const fog = try graph.unloadOwner(7);
    try testing.expectEqual(@as(usize, 1), fog.passes);
    try testing.expectEqual(@as(usize, 1), fog.extractors);
    try testing.expectEqual(@as(usize, 2), fog.resources);
    try testing.expectEqual(@as(usize, 0), graph.compiled().len);
    try testing.expect(extracts.lane("weather.wind") == null);
    try testing.expect(graph.resources.find("scene.color") != null);
}

test "owner unload is refused by an ordering edge and the host cannot be unloaded" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.registerPass(pass("host.base", 0, &.{}, &.{}));
    try graph.registerPass(pass("ext.base", 7, &.{}, &.{}));
    var follower = pass("ext.follow", 8, &.{}, &.{});
    follower.after = &.{"ext.base"};
    try graph.registerPass(follower);

    try testing.expectError(error.OwnerInUse, graph.unloadOwner(7));
    try testing.expectError(error.InvalidOwner, graph.unloadOwner(0));
    try testing.expectEqual(@as(usize, 3), graph.passCount());
}

test "passes cannot write extracted or host resources unless they are host passes" {
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.declareResource(.{ .name = "swapchain", .kind = .host });
    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 7));
    try testing.expectError(error.ReservedResourceKind, graph.declareResource(.{ .name = "raw", .kind = .extracted }));
    try testing.expectError(error.ProtectedResourceWrite, graph.registerPass(pass("ext.swap", 7, &.{}, &.{"swapchain"})));
    try testing.expectError(error.ProtectedResourceWrite, graph.registerPass(pass("ext.wind", 7, &.{}, &.{"weather.wind"})));
    try graph.registerPass(pass("host.present", 0, &.{}, &.{"swapchain"}));
    try testing.expectEqual(@as(usize, 1), graph.passCount());
}

fn failingExecute(_: ?*anyopaque, _: *const ExtractRegistry) anyerror!void {
    return error.InjectedFailure;
}

test "runFrame applies each pass failure policy" {
    var world = newWorld();
    defer world.deinit();
    var extracts = ExtractRegistry.init(testing.allocator);
    defer extracts.deinit();
    var graph = RenderGraph.init(testing.allocator, &extracts);
    defer graph.deinit();
    try graph.registerExtractor(WithoutHidden.descriptor("weather.wind", 0));
    var skipped = pass("skip.me", 0, &.{}, &.{});
    skipped.execute = failingExecute;
    skipped.failure = .skip_pass;
    try graph.registerPass(skipped);
    var fallback = pass("fallback.me", 0, &.{}, &.{});
    fallback.execute = failingExecute;
    fallback.failure = .fallback;
    try graph.registerPass(fallback);

    _ = try extracts.extractFrame(&world);
    const report = try graph.runFrame();
    try testing.expectEqual(@as(usize, 0), report.passes_run);
    try testing.expectEqual(@as(usize, 1), report.passes_skipped);
    try testing.expectEqual(@as(usize, 1), report.passes_fallback);
    try testing.expectEqual(@as(u64, 1), report.epoch);

    var strict_extracts = ExtractRegistry.init(testing.allocator);
    defer strict_extracts.deinit();
    var strict = RenderGraph.init(testing.allocator, &strict_extracts);
    defer strict.deinit();
    var boom = pass("boom", 0, &.{}, &.{});
    boom.execute = failingExecute;
    try strict.registerPass(boom);
    _ = try strict_extracts.extractFrame(&world);
    try testing.expectError(error.InjectedFailure, strict.runFrame());
}

test "disabled and gated entities are not extracted unless the extractor names the component" {
    var world = newWorld();
    defer world.deinit();
    var gate: engine.VisibilityGate = .{};
    const shown = try world.spawn();
    const disabled = try world.spawn();
    const gated = try world.spawn();
    for ([_]engine.EntityHandle{ shown, disabled, gated }) |entity| try world.set(entity, WindSettings, .{ .direction = 1, .strength = 2 });
    try world.set(disabled, engine.Disabled, .{});
    try world.setVisibilityGate(gated, &gate);
    const Plain = extract.ComponentExtractor(WindSettings, WindUniform, extractWind, .{});
    const OnlyDisabled = extract.ComponentExtractor(WindSettings, WindUniform, extractWind, .{ .with = &.{engine.Disabled} });

    var registry = ExtractRegistry.init(testing.allocator);
    defer registry.deinit();
    try registry.register(Plain.descriptor("wind", 7));
    try registry.register(OnlyDisabled.descriptor("wind.disabled", 7));
    _ = try registry.extractFrame(&world);
    const rows = registry.lane("wind").?.rows(WindUniform).?;
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(world.getGuid(shown).?, rows[0].entity_guid);
    const hidden = registry.lane("wind.disabled").?.rows(WindUniform).?;
    try testing.expectEqual(@as(usize, 1), hidden.len);
    try testing.expectEqual(world.getGuid(disabled).?, hidden[0].entity_guid);
    _ = world.remove(disabled, engine.Disabled) catch unreachable;
    _ = try registry.extractFrame(&world);
    try testing.expectEqual(@as(usize, 2), registry.lane("wind").?.count());
}
