//! Runtime introspection tests: reads, patches, queued edits, ownership, JSON and field metadata.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const reflection = engine.reflection;
const introspection = engine.introspection;

const Mode = enum { calm, storm };

const Weather = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Weather",
        .version = 2,
        .fields = .{
            .wind = .{ .script_visible = true },
            .mode = .{ .script_visible = true },
            .rain = .{ .script_visible = true, .min = 0, .max = 1 },
            .seed = .{ .read_only = true, .script_visible = true },
        },
    };
    wind: Wind = .{},
    mode: Mode = .calm,
    rain: f32 = 0.25,
    seed: u64 = 7,
    secret: i32 = 42,
};

const Wind = struct {
    pub const reflection = .{ .fields = .{ .speed = .{ .script_visible = true } } };
    speed: f32 = 1,
    internal: u8 = 3,
};

const Agent = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Agent",
        .version = 1,
        .fields = .{ .goal = .{ .script_visible = true }, .state = .{ .script_visible = true } },
    };
    goal: ?[2]f32 = null,
    state: union(enum) { idle, chasing: u32 } = .idle,
};

const Quality = enum(u32) { low = 1, high = 5 };

const Health = extern struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Health",
        .version = 1,
        .fields = .{
            .current = .{ .min = 0, .max = 100, .label = "Health", .units = "hp", .range = .{ .min = 0, .max = 50 } },
            .maximum = .{ .read_only = true },
        },
    };
    current: f32 = 10,
    maximum: f32 = 100,
    quality: Quality = .low,
};

fn jsonOf(value: *const reflection.ReflectValue) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    var stringify: std.json.Stringify = .{ .writer = &out.writer };
    try reflection.json.write(value, &stringify);
    return out.toOwnedSlice();
}

fn expectJson(app: *engine.App, target: introspection.Target, view: introspection.View, expected: []const u8) !void {
    var value = try app.introspection.read(app, testing.allocator, target, view);
    defer value.deinit(testing.allocator);
    const text = try jsonOf(&value);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "resources are read and patched by name with the policies of the origin" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerReflectedResource(Weather);
    try app.registerReflectedResource(Weather);
    try testing.expectEqual(@as(usize, 1), app.introspection.list().len);
    const target: introspection.Target = .{ .resource = "test.Weather" };
    try testing.expect(!app.introspection.exists(&app, target));
    try testing.expectError(error.ResourceNotFound, app.introspection.read(&app, testing.allocator, target, .full));
    try testing.expectError(error.TypeNotReflected, app.introspection.read(&app, testing.allocator, .{ .resource = "test.Other" }, .full));
    try testing.expectError(error.TypeNotReflected, app.introspection.read(&app, testing.allocator, .{ .component = .{ .entity = .invalid, .name = "test.Weather" } }, .full));

    try app.resources.insert(Weather, .{});
    try expectJson(&app, target, .full, "{\"wind\":{\"speed\":1,\"internal\":3},\"mode\":\"calm\",\"rain\":0.25,\"seed\":7,\"secret\":42}");
    try expectJson(&app, target, .remote, "{\"wind\":{\"speed\":1},\"mode\":\"calm\",\"rain\":0.25,\"seed\":7}");

    try app.introspection.patch(&app, target, .remote, &.{
        .{ .path = "wind.speed", .value = .{ .float = 4 } },
        .{ .path = "rain", .value = .{ .float = 1 } },
    });
    const weather = app.resources.get(Weather).?;
    try testing.expectEqual(@as(f32, 4), weather.wind.speed);

    // A bad entry leaves everything as it was.
    try testing.expectError(error.OutOfRange, app.introspection.patch(&app, target, .local, &.{
        .{ .path = "wind.speed", .value = .{ .float = 9 } },
        .{ .path = "rain", .value = .{ .float = 2 } },
    }));
    try testing.expectError(error.ReadOnlyField, app.introspection.patch(&app, target, .local, &.{.{ .path = "seed", .value = .{ .unsigned = 1 } }}));
    try testing.expectError(error.PropertyNotFound, app.introspection.patch(&app, target, .remote, &.{.{ .path = "secret", .value = .{ .signed = 1 } }}));
    try testing.expectEqual(@as(f32, 4), weather.wind.speed);
    try app.introspection.patch(&app, target, .local, &.{.{ .path = "secret", .value = .{ .signed = 1 } }});
    try testing.expectEqual(@as(i32, 1), weather.secret);
}

test "component patches go through the world and dead entities fail" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try app.registerInspectableComponent(Agent);
    _ = try app.registerReflectedComponent(Health);
    const entity = try app.world.spawn();
    const target: introspection.Target = .{ .component = .{ .entity = entity, .name = "test.Agent" } };
    try testing.expectError(error.ComponentNotFound, app.introspection.read(&app, testing.allocator, target, .full));
    try app.world.set(entity, Agent, .{});

    const info = app.introspection.find(.component, "test.Agent").?;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"goal\":[1,2.5],\"state\":{\"chasing\":9}}", .{});
    defer parsed.deinit();
    var tree = try reflection.json.parse(testing.allocator, info.descriptor, parsed.value);
    defer tree.deinit(testing.allocator);
    try app.introspection.patch(&app, target, .remote, &.{
        .{ .path = "goal", .value = tree.object[0].value },
        .{ .path = "state", .value = tree.object[1].value },
    });
    try testing.expectEqual(@as(u32, 9), app.world.get(entity, Agent).?.state.chasing);
    try expectJson(&app, target, .remote, "{\"goal\":[1,2.5],\"state\":{\"chasing\":9}}");

    _ = try app.world.despawn(entity);
    try testing.expectError(error.EntityNotAlive, app.introspection.read(&app, testing.allocator, target, .full));
}

var seen_wind: f32 = 0;
var direct_error: ?anyerror = null;
var queued_id: u64 = 0;

fn editingSystem(ctx: *engine.SystemContext) !void {
    seen_wind = ctx.resources.get(Weather).?.wind.speed;
    const app = ctx.resources.get(AppRef).?.app;
    const target: introspection.Target = .{ .resource = "test.Weather" };
    const entries = [_]reflection.patch.Entry{.{ .path = "wind.speed", .value = .{ .float = seen_wind + 1 } }};
    direct_error = if (app.introspection.patch(app, target, .local, &entries)) |_| null else |err| err;
    queued_id = try app.introspection.queuePatch(target, .local, &entries);
}
const AppRef = struct { app: *engine.App };

test "edits from systems wait for the next frame boundary" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerReflectedResource(Weather);
    try app.resources.insert(Weather, .{});
    try app.resources.insert(AppRef, .{ .app = &app });
    try app.addSystem(.{ .name = "test.edit", .stage = .update, .run = editingSystem });
    try app.tick(0.016);
    try testing.expectEqual(@as(?anyerror, error.EcsExecuting), direct_error);
    try testing.expectEqual(@as(f32, 1), app.resources.get(Weather).?.wind.speed);
    const first = queued_id;
    try testing.expect(app.introspection.outcome(first) == null);
    try app.tick(0.016);
    try testing.expectEqual(@as(f32, 2), seen_wind);
    try testing.expectEqual(@as(?anyerror, null), app.introspection.outcome(first).?.err);

    app.introspection.max_queued_edits = 2;
    const target: introspection.Target = .{ .resource = "test.Weather" };
    const bad = try app.introspection.queuePatch(target, .remote, &.{.{ .path = "secret", .value = .{ .signed = 0 } }});
    try testing.expectError(error.EditQueueFull, app.introspection.queuePatch(target, .local, &.{}));
    const logged = app.diagnostics.count();
    try app.tick(0.016);
    try testing.expectEqual(@as(?anyerror, error.PropertyNotFound), app.introspection.outcome(bad).?.err);
    try testing.expectEqual(logged + 1, app.diagnostics.count());
    // Left queued on purpose: `deinit` frees it.
}

fn queueEdits(app: *engine.App, failures: *std.atomic.Value(u32)) void {
    for (0..edits_per_thread) |i| {
        _ = app.introspection.queuePatch(.{ .resource = "test.Weather" }, .local, &.{
            .{ .path = "rain", .value = .{ .float = @as(f64, @floatFromInt(i)) / edits_per_thread } },
        }) catch {
            _ = failures.fetchAdd(1, .monotonic);
        };
    }
}
const edits_per_thread = 50;

test "edits may be queued from other threads while frames run" {
    var app = engine.App.init(std.heap.smp_allocator, .{});
    defer app.deinit();
    try app.registerReflectedResource(Weather);
    try app.resources.insert(Weather, .{});
    var failures: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, queueEdits, .{ &app, &failures });
    for (0..20) |_| try app.tick(0.001);
    for (threads) |thread| thread.join();
    try app.tick(0.001);
    // The queue holds more than all threads send, so no edit may be lost, and every one is valid.
    try testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), app.diagnostics.count());
    const last = try app.introspection.queuePatch(.{ .resource = "test.Weather" }, .local, &.{.{ .path = "rain", .value = .{ .float = 1 } }});
    try testing.expectEqual(@as(u64, threads.len * edits_per_thread + 1), last);
    try app.tick(0.001);
    try testing.expectEqual(@as(f32, 1), app.resources.get(Weather).?.rain);
}

const HookPlugin = struct {
    pub const id = "test.hook";
    var runs: u32 = 0;
    pub fn build(app: *engine.App) !void {
        try app.addFrameBoundaryHook(.{ .context = &runs, .run = run });
    }
    fn run(context: *anyopaque, app: *engine.App) void {
        const count: *u32 = @ptrCast(@alignCast(context));
        count.* += 1;
        std.debug.assert(!app.scheduler.isExecuting());
        _ = app.world.spawn() catch unreachable;
    }
};

test "frame boundary hooks run before systems and leave with their plugin" {
    HookPlugin.runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(HookPlugin);
    try app.tick(0.016);
    try app.tickFixed();
    try testing.expectEqual(@as(u32, 2), HookPlugin.runs);
    try testing.expectEqual(@as(usize, 2), app.world.entity_count);
    app.shutdown();
    try testing.expectEqual(@as(usize, 0), app.frame_hooks.items.len);
}

test "a watch reports the changed paths" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerReflectedResource(Weather);
    try app.resources.insert(Weather, .{});
    var watch = try introspection.PropertyWatch.init(testing.allocator, .{ .resource = "test.Weather" }, .remote);
    defer watch.deinit();
    var first = try watch.poll(&app);
    defer first.deinit();
    try testing.expectEqual(@as(usize, 0), first.paths.len);
    const weather = app.resources.get(Weather).?;
    weather.wind.speed = 8;
    weather.mode = .storm;
    weather.secret = 0;
    var second = try watch.poll(&app);
    defer second.deinit();
    try testing.expectEqual(@as(usize, 2), second.paths.len);
    try testing.expectEqualStrings("wind.speed", second.paths[0]);
    try testing.expectEqualStrings("mode", second.paths[1]);
    try testing.expectEqualStrings("storm", watch.latest().?.getPath("mode").?.string);
}

const TypePlugin = struct {
    pub const id = "test.types";
    pub fn build(app: *engine.App) !void {
        try app.registerReflectedResource(Weather);
        _ = try app.registerReflectedComponent(Health);
    }
};

test "types registered by a plugin leave with it" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(TypePlugin);
    try app.initialize();
    try testing.expectEqual(@as(usize, 2), app.introspection.list().len);
    app.shutdown();
    try testing.expectEqual(@as(usize, 0), app.introspection.list().len);
}

test "flat schemas carry field metadata and checked writes enforce it" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try app.registerReflectedComponent(Health);
    const schema = app.types.getByName("test.Health").?;
    const current = schema.fields[0].metadata;
    try testing.expectEqualStrings("Health", current.label.?);
    try testing.expectEqualStrings("hp", current.units.?);
    try testing.expectEqual(@as(?f64, 50), current.range.?.max);
    try testing.expectEqualStrings("high", schema.fields[2].metadata.enum_values[1].name);
    try testing.expectEqual(@as(u32, 5), schema.fields[2].metadata.enum_values[1].value);

    var health: Health = .{};
    const bytes = std.mem.asBytes(&health);
    const set = engine.TypeRegistry.setFieldChecked;
    try set(schema, bytes, "current", .{ .f32_t = 60 });
    try testing.expectEqual(@as(f32, 60), health.current);
    try testing.expectError(error.OutOfRange, set(schema, bytes, "current", .{ .f32_t = 101 }));
    try testing.expectError(error.OutOfRange, set(schema, bytes, "current", .{ .f32_t = std.math.nan(f32) }));
    try testing.expectError(error.ReadOnlyField, set(schema, bytes, "maximum", .{ .f32_t = 1 }));
    try testing.expectError(error.UnknownVariant, set(schema, bytes, "quality", .{ .enum_u32_t = 2 }));
    try testing.expectError(error.FieldNotFound, set(schema, bytes, "nope", .{ .f32_t = 1 }));
    try testing.expectEqual(@as(f32, 60), health.current);
}

test "JSON is checked against the descriptor" {
    const desc = reflection.native.describe(Weather);
    const cases = [_]struct { text: []const u8, err: anyerror }{
        .{ .text = "{\"mode\":\"hail\"}", .err = error.UnknownVariant },
        .{ .text = "{\"nope\":1}", .err = error.UnknownField },
        .{ .text = "{\"rain\":\"wet\"}", .err = error.TypeMismatch },
        .{ .text = "{\"seed\":-1}", .err = error.OutOfRange },
        .{ .text = "[]", .err = error.TypeMismatch },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, case.text, .{});
        defer parsed.deinit();
        try testing.expectError(case.err, reflection.json.parse(testing.allocator, desc, parsed.value));
    }
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"seed\":18446744073709551615}", .{});
    defer parsed.deinit();
    var big = try reflection.json.parse(testing.allocator, desc, parsed.value);
    defer big.deinit(testing.allocator);
    try testing.expectEqual(std.math.maxInt(u64), big.object[0].value.unsigned);
}

const Follows = struct {
    pub const relationship = .{};
};

test "relations are listed and followed by id" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.world.relations.register(Follows, &app.world);
    const a = try app.world.spawn();
    const b = try app.world.spawn();
    const c = try app.world.spawn();
    _ = try app.world.relations.connect(Follows, a, c);
    _ = try app.world.relations.connect(Follows, b, c);
    const relations = try app.world.relations.listRelations(testing.allocator);
    defer testing.allocator.free(relations);
    const info = for (relations) |relation| {
        if (relation.edge_count == 2) break relation;
    } else return error.MissingRelation;
    var out: std.ArrayList(engine.EntityHandle) = .empty;
    defer out.deinit(testing.allocator);
    try app.world.relations.appendRelated(testing.allocator, info.id, c, .sources, &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    out.clearRetainingCapacity();
    try app.world.relations.appendRelated(testing.allocator, info.id, a, .targets, &out);
    try testing.expectEqualSlices(engine.EntityHandle, &.{c}, out.items);
    try app.world.relations.appendRelated(testing.allocator, "nope", a, .targets, &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
}

const HitPointsV1 = extern struct {
    pub const reflection = .{ .namespace = "game", .name = "HitPoints", .version = 1, .fields = .{ .value = .{ .script_visible = true } } };
    value: f32 = 1,
};
const HitPointsV2 = extern struct {
    pub const reflection = .{ .namespace = "game", .name = "HitPoints", .version = 2, .fields = .{ .value = .{ .script_visible = true } } };
    value: f32 = 2,
    shield: f32 = 5,
};
const HitPointsClash = extern struct {
    pub const reflection = .{ .namespace = "game", .name = "HitPoints", .version = 2, .fields = .{ .value = .{ .script_visible = true } } };
    value: f32 = 2,
    shield: f32 = 5,
};

test "versions of one type live side by side and a name addresses the present one" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try app.registerReflectedComponent(HitPointsV2);
    _ = try app.registerReflectedComponent(HitPointsV1);
    try testing.expectError(error.ReflectedTypeConflict, app.registerInspectableComponent(HitPointsClash));
    const registry = &app.introspection;
    try testing.expectEqual(@as(u32, 2), registry.find(.component, "game.HitPoints").?.version);
    try testing.expectEqual(@as(u32, 1), registry.findVersion(.component, "game.HitPoints", 1).?.version);

    const old = try app.world.spawn();
    try app.world.set(old, HitPointsV1, .{});
    const target: engine.introspection.Target = .{ .component = .{ .entity = old, .name = "game.HitPoints" } };
    try testing.expect(registry.exists(&app, target));
    try registry.patch(&app, target, .remote, &.{.{ .path = "value", .value = .{ .float = 9 } }});
    try testing.expectEqual(@as(f32, 9), app.world.get(old, HitPointsV1).?.value);
    try app.world.set(old, HitPointsV2, .{});
    try testing.expectEqual(@as(u32, 2), registry.resolve(&app, target).?.version);
    try testing.expectError(error.EntityNotAlive, registry.read(&app, testing.allocator, .{ .component = .{ .entity = .invalid, .name = "game.HitPoints" } }, .full));
}

const HookLog = struct {
    text: [16]u8 = undefined,
    len: usize = 0,

    fn add(raw: *anyopaque, letter: u8) void {
        const self: *HookLog = @ptrCast(@alignCast(raw));
        self.text[self.len] = letter;
        self.len += 1;
    }
    fn first(raw: *anyopaque, _: *engine.App) void {
        add(raw, 'a');
    }
    fn removesItself(raw: *anyopaque, app: *engine.App) void {
        add(raw, 'b');
        _ = app.removeFrameBoundaryHooks(502);
    }
    fn removesOthers(raw: *anyopaque, app: *engine.App) void {
        add(raw, 'c');
        // One hook that already ran and one that has not.
        _ = app.removeFrameBoundaryHooks(501);
        _ = app.removeFrameBoundaryHooks(504);
    }
    fn last(raw: *anyopaque, _: *engine.App) void {
        add(raw, 'e');
    }
};

test "frame boundary hooks may remove hooks without skipping any" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    var log: HookLog = .{};
    for ([_]*const fn (*anyopaque, *engine.App) void{ HookLog.first, HookLog.removesItself, HookLog.removesOthers, HookLog.first, HookLog.last }, 501..) |run, owner| {
        try app.addFrameBoundaryHook(.{ .owner_id = owner, .context = &log, .run = run });
    }
    try app.tick(0.01);
    try testing.expectEqualStrings("abce", log.text[0..log.len]);
    log.len = 0;
    try app.tick(0.01);
    try testing.expectEqualStrings("ce", log.text[0..log.len]);
}

test "long names are cut between characters" {
    try testing.expectEqual(@as(usize, 3), engine.profiling.utf8Prefix("abc", 8));
    try testing.expectEqual(@as(usize, 2), engine.profiling.utf8Prefix("abç", 3));
    try testing.expectEqual(@as(usize, 4), engine.profiling.utf8Prefix("abçd", 4));
    try testing.expectEqual(@as(usize, 1), engine.profiling.utf8Prefix("a\u{1F600}", 4));
    // Bytes that are not UTF-8 still fill the space.
    try testing.expectEqual(@as(usize, 6), engine.profiling.utf8Prefix(&@as([9]u8, @splat(0x80)), 6));
    var profiler = try engine.Profiler.init(testing.allocator, .{ .frames = 2, .spans_per_frame = 4 });
    defer profiler.deinit();
    profiler.beginFrame();
    profiler.beginSpan("ab" ++ "çãoçãoçãoçãoçãoçãoçãoçãoçãoçãoçãoçãoçãoçãoçãoção", "x").end();
    _ = profiler.endFrame();
    var frame = (try profiler.copyFrame(testing.allocator, 0)).?;
    defer frame.deinit(testing.allocator);
    try testing.expect(std.unicode.utf8ValidateSlice(frame.spans[0].name()));
}

test "metric sources with an interval wait for the registry clock" {
    var registry = engine.MetricsRegistry.init(testing.allocator);
    defer registry.deinit();
    const Source = struct {
        fn sample(raw: *anyopaque, _: *engine.MetricsRegistry) void {
            const runs: *u32 = @ptrCast(@alignCast(raw));
            runs.* += 1;
        }
    };
    var every: u32 = 0;
    var slow: u32 = 0;
    try registry.addSource(.{ .context = &every, .sample = Source.sample });
    try registry.addSource(.{ .context = &slow, .min_interval_s = 0.25, .sample = Source.sample });
    for (0..10) |_| {
        registry.sampleSources();
        registry.advance(0.05);
    }
    try testing.expectEqual(@as(u32, 10), every);
    try testing.expectEqual(@as(u32, 2), slow);
}
