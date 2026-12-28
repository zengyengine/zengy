//! Tests of the system error handler, error notes and the seeded system order.
const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

const App = engine.App;
const SystemContext = engine.SystemContext;
const SystemFailure = engine.SystemFailure;
const SystemErrorAction = engine.SystemErrorAction;

const Marker = struct {};
const dt = 1.0 / 60.0;

const Recorder = struct {
    action: SystemErrorAction,
    calls: usize = 0,
    names: [8][32]u8 = undefined,
    name_lens: [8]usize = @splat(0),
    notes: [512]u8 = undefined,
    notes_len: usize = 0,
    err: anyerror = error.None,
    schedule: [32]u8 = undefined,
    schedule_len: usize = 0,

    fn handle(raw: ?*anyopaque, failure: *const SystemFailure) SystemErrorAction {
        const self: *Recorder = @ptrCast(@alignCast(raw.?));
        @memcpy(self.names[self.calls][0..failure.system.len], failure.system);
        self.name_lens[self.calls] = failure.system.len;
        @memcpy(self.notes[0..failure.context.len], failure.context);
        self.notes_len = failure.context.len;
        @memcpy(self.schedule[0..failure.schedule.len], failure.schedule);
        self.schedule_len = failure.schedule.len;
        self.err = failure.err;
        self.calls += 1;
        return self.action;
    }

    fn handler(self: *Recorder) engine.SystemErrorHandler {
        return .{ .context = self, .handle = handle };
    }

    fn name(self: *const Recorder, index: usize) []const u8 {
        return self.names[index][0..self.name_lens[index]];
    }
};

var after_runs: usize = 0;

fn spawnMarker(ctx: *SystemContext) !void {
    try ctx.commands.set(try ctx.commands.spawn(), Marker, .{});
}

fn openLevel(ctx: *SystemContext) !void {
    errdefer ctx.addErrorContext("opening level {d}", .{3});
    return ctx.fail(error.MissingMesh, "mesh '{s}'", .{"rock"});
}

fn failing(ctx: *SystemContext) !void {
    try spawnMarker(ctx);
    try openLevel(ctx);
}

fn after(_: *SystemContext) !void {
    after_runs += 1;
}

fn countMarkers(app: *App) !usize {
    var query = try app.world.query(.{ .read = .{Marker} });
    defer query.deinit();
    var count: usize = 0;
    while (query.next()) |_| count += 1;
    return count;
}

fn addThree(app: *App, affinity: engine.scheduler.ThreadAffinity) !void {
    try app.addSystem(.{ .name = "first", .run = spawnMarker, .thread_affinity = affinity });
    try app.addSystem(.{ .name = "broken", .run = failing, .thread_affinity = affinity });
    try app.addSystem(.{ .name = "last", .run = spawnMarker, .thread_affinity = affinity });
}

test "without a handler a system error stops the frame and is logged with its name and notes" {
    var app = App.init(testing.allocator, .{});
    defer app.deinit();
    try addThree(&app, .main);
    try testing.expectError(error.MissingMesh, app.tick(dt));
    try testing.expectEqual(@as(usize, 0), try countMarkers(&app));
    const record = app.diagnostics.get(app.diagnostics.count() - 1).?;
    try testing.expectEqualStrings("system 'broken' in 'update' failed: MissingMesh: mesh 'rock'; opening level 3", record.message);
}

test "a skipped system keeps the frame going and loses only its own commands" {
    for ([_]bool{ false, true }) |parallel| {
        var recorder: Recorder = .{ .action = .skip };
        var app = App.init(testing.allocator, .{ .system_error_handler = recorder.handler(), .enable_parallel = parallel, .parallel_threads = 2 });
        defer app.deinit();
        try addThree(&app, .any);
        try app.tick(dt);
        try app.tick(dt);
        try testing.expectEqual(@as(usize, 4), try countMarkers(&app));
        try testing.expectEqual(@as(usize, 2), recorder.calls);
        try testing.expectEqualStrings("broken", recorder.name(0));
        try testing.expectEqualStrings("update", recorder.schedule[0..recorder.schedule_len]);
        try testing.expectEqualStrings("mesh 'rock'; opening level 3", recorder.notes[0..recorder.notes_len]);
        try testing.expectEqual(error.MissingMesh, recorder.err);
        if (parallel) try testing.expect(app.scheduler.stats.parallel_systems > 0);
    }
}

test "a disabled system fails once and can be enabled again" {
    var recorder: Recorder = .{ .action = .disable };
    var app = App.init(testing.allocator, .{ .system_error_handler = recorder.handler() });
    defer app.deinit();
    try addThree(&app, .main);
    for (0..3) |_| try app.tick(dt);
    try testing.expectEqual(@as(usize, 1), recorder.calls);
    try testing.expectEqual(@as(?bool, false), app.scheduler.isSystemEnabled("broken"));
    try app.scheduler.setSystemEnabled("broken", true);
    try app.tick(dt);
    try testing.expectEqual(@as(usize, 2), recorder.calls);
}

test "a handler may still stop the frame" {
    var recorder: Recorder = .{ .action = .propagate };
    var app = App.init(testing.allocator, .{ .system_error_handler = recorder.handler() });
    defer app.deinit();
    try app.addSystem(.{ .name = "broken", .run = failing });
    try app.addSystem(.{ .name = "after", .run = after });
    after_runs = 0;
    try testing.expectError(error.MissingMesh, app.tick(dt));
    try testing.expectEqual(@as(usize, 0), after_runs);
}

test "the ready-made handlers log every failure" {
    var app = App.init(testing.allocator, .{ .system_error_handler = .log_and_disable });
    defer app.deinit();
    try app.addSystem(.{ .name = "broken", .run = failing });
    for (0..3) |_| try app.tick(dt);
    var failures: usize = 0;
    for (0..app.diagnostics.count()) |i| {
        if (std.mem.eql(u8, app.diagnostics.get(i).?.subsystem, "scheduler")) failures += 1;
    }
    try testing.expectEqual(@as(usize, 1), failures);
}

test "notes that do not fit are cut at a character boundary" {
    var notes: engine.scheduler.ErrorNotes = .{};
    notes.add("first", .{});
    for (0..400) |_| notes.add("\u{00e9}", .{});
    try testing.expect(notes.len <= engine.scheduler.ErrorNotes.capacity);
    try testing.expect(std.unicode.utf8ValidateSlice(notes.text()));
    try testing.expect(std.mem.startsWith(u8, notes.text(), "first; \u{00e9}; "));
    var long: engine.scheduler.ErrorNotes = .{};
    const euros: [300][3]u8 = @splat("\u{20ac}".*);
    long.add("{s}", .{std.mem.sliceAsBytes(&euros)});
    try testing.expect(std.unicode.utf8ValidateSlice(long.text()));
    try testing.expect(long.len > engine.scheduler.ErrorNotes.capacity - 4);
}

// ---- seeded order ---------------------------------------------------------------------------------------------------

var trace: [32]u8 = undefined;
var trace_len: usize = 0;

fn recordLetter(comptime letter: u8) engine.scheduler.SystemFn {
    return struct {
        fn run(_: *SystemContext) anyerror!void {
            trace[trace_len] = letter;
            trace_len += 1;
        }
    }.run;
}

fn runWithSeed(seed: ?u64, out: *[8]u8) !void {
    var app = App.init(testing.allocator, .{ .system_order_seed = seed });
    defer app.deinit();
    inline for ("abcdefg") |letter| {
        const name = [_]u8{letter};
        try app.addSystem(.{ .name = &name, .run = recordLetter(letter) });
    }
    try app.addSystem(.{ .name = "h", .run = recordLetter('h'), .before = &.{"b"}, .after = &.{"g"} });
    trace_len = 0;
    try app.tick(dt);
    try testing.expectEqual(@as(usize, 8), trace_len);
    out.* = trace[0..8].*;
}

test "a seed shuffles unordered systems, repeats, and keeps the declared constraints" {
    var plain: [8]u8 = undefined;
    try runWithSeed(null, &plain);
    try testing.expectEqualStrings("acdefghb", &plain);
    var different: usize = 0;
    for (0..32) |seed| {
        var first: [8]u8 = undefined;
        var second: [8]u8 = undefined;
        try runWithSeed(seed, &first);
        try runWithSeed(seed, &second);
        try testing.expectEqualStrings(&first, &second);
        const g = std.mem.indexOfScalar(u8, &first, 'g').?;
        const h = std.mem.indexOfScalar(u8, &first, 'h').?;
        const b = std.mem.indexOfScalar(u8, &first, 'b').?;
        try testing.expect(g < h and h < b);
        if (!std.mem.eql(u8, &plain, &first)) different += 1;
    }
    try testing.expect(different > 24);
}

test "setOrderSeed reorders a schedule that already ran and null restores it" {
    var app = App.init(testing.allocator, .{});
    defer app.deinit();
    inline for ("abcdefgh") |letter| {
        const name = [_]u8{letter};
        try app.addSystem(.{ .name = &name, .run = recordLetter(letter) });
    }
    trace_len = 0;
    try app.tick(dt);
    try testing.expectEqualStrings("abcdefgh", trace[0..8]);
    try app.scheduler.setOrderSeed(7);
    trace_len = 0;
    try app.tick(dt);
    try testing.expect(!std.mem.eql(u8, "abcdefgh", trace[0..8]));
    try app.scheduler.setOrderSeed(null);
    trace_len = 0;
    try app.tick(dt);
    try testing.expectEqualStrings("abcdefgh", trace[0..8]);
}
