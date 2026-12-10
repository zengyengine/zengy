//! Headless custom schedules example (milestone A04).
//!
//! Two package-style plugins add named schedules without touching the core `Stage` enum. Every registration
//! a plugin makes is owned by its plugin id:
//! - `NetworkPlugin` registers `network.prediction`, a manual schedule: only `App.runSchedule` runs it. Its
//!   `network.predict` system is registered first but names `network.sample` in an `after` edge, so the edge
//!   decides the run order.
//! - `CyclePlugin` registers `network.cycle`, a manual schedule whose two systems name each other in `after`
//!   edges. The cycle is found when the App initializes, so `App.initialize` fails with
//!   `error.DependencyCycle`, logs a diagnostic, and rolls the plugin back.
//!
//! The tests check that automatic frames never run a manual schedule, that the cycle is rejected with a
//! diagnostic before any system runs, and that `App.tryShutdown` runs the plugin's stop hook, which removes the
//! schedules and systems the plugin owns. The file is a test root: `zig build test` runs its assertions with
//! the core suite. It needs no window or GPU.

const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;
const testing = std.testing;

/// Records the order in which systems ran, one byte per run. Its capacity is far above what the tests write.
const Trace = struct {
    bytes: [8]u8 = std.mem.zeroes([8]u8),
    len: usize = 0,

    fn push(self: *Trace, byte: u8) void {
        std.debug.assert(self.len < self.bytes.len);
        self.bytes[self.len] = byte;
        self.len += 1;
    }

    fn slice(self: *const Trace) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// First system of `network.prediction`. Recorded as `s`.
fn sampleInput(trace: sp.ResMut(Trace)) void {
    trace.get().push('s');
}

/// Second system of `network.prediction`, held behind `network.sample` by an `after` edge. Recorded as `p`.
fn predictNext(trace: sp.ResMut(Trace)) void {
    trace.get().push('p');
}

/// One member of the cyclic schedule. If it ever ran, `x` would appear in the trace.
fn cycleFirst(trace: sp.ResMut(Trace)) void {
    trace.get().push('x');
}

/// The other member of the cyclic schedule. If it ever ran, `y` would appear in the trace.
fn cycleSecond(trace: sp.ResMut(Trace)) void {
    trace.get().push('y');
}

/// Id of `network.prediction`, chosen by `NetworkPlugin.build`. Tests read it after `App.initialize`.
var prediction_id: engine.ScheduleId = engine.ScheduleId.invalid;
/// Id of `network.cycle`, chosen by `CyclePlugin.build`.
var cycle_id: engine.ScheduleId = engine.ScheduleId.invalid;

/// Owns `network.prediction`. Its stop hook removes the schedule and its systems at teardown.
const NetworkPlugin = struct {
    /// Stable plugin id. The App derives the owner id of every registration from it.
    pub const id = "example.network";

    /// Registers the schedule and its systems during the build phase, using only the public `App` API.
    pub fn build(app: *engine.App) !void {
        prediction_id = try app.registerSchedule(.{ .name = "network.prediction" });
        // `predict` is registered before `sample`: its `after` edge, not the registration order, decides the run order.
        try app.addTypedSystemToSchedule(prediction_id, predictNext, .{
            .name = "network.predict",
            .after = &.{"network.sample"},
        });
        try app.addTypedSystemToSchedule(prediction_id, sampleInput, .{ .name = "network.sample" });
    }
};

/// Owns `network.cycle`. Its systems depend on each other, so the plugin's build can register them but the App
/// cannot initialize with them.
const CyclePlugin = struct {
    /// Stable plugin id, distinct from `NetworkPlugin`.
    pub const id = "example.network-cycle";

    /// Registers the cyclic schedule. The cycle is only found when the App builds its schedules.
    pub fn build(app: *engine.App) !void {
        cycle_id = try app.registerSchedule(.{ .name = "network.cycle" });
        try app.addTypedSystemToSchedule(cycle_id, cycleFirst, .{
            .name = "network.cycle.first",
            .after = &.{"network.cycle.second"},
        });
        try app.addTypedSystemToSchedule(cycle_id, cycleSecond, .{
            .name = "network.cycle.second",
            .after = &.{"network.cycle.first"},
        });
    }
};

/// Inserts the trace resource, registers `NetworkPlugin` and initializes the app, which runs the plugin's build.
fn startApp(app: *engine.App) !void {
    try app.resources.insert(Trace, .{});
    try app.addPlugin(NetworkPlugin);
    try app.initialize();
}

/// Returns the bytes recorded so far. The slice points into the resource and is valid until the next run.
fn traceOf(app: *engine.App) []const u8 {
    return app.resources.getConst(Trace).?.slice();
}

test "a manual schedule runs its systems in after-edge order, and only when the host asks" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try startApp(&app);

    // Automatic frames never run a manual schedule, so the trace stays empty.
    try app.tick(1.0 / 60.0);
    try app.tick(1.0 / 60.0);
    try testing.expectEqualStrings("", traceOf(&app));

    try app.runSchedule(prediction_id, .{});
    try testing.expectEqualStrings("sp", traceOf(&app));

    // A frame after the explicit run still adds nothing; only the next explicit run does.
    try app.tick(1.0 / 60.0);
    try testing.expectEqualStrings("sp", traceOf(&app));
    try app.runSchedule(prediction_id, .{ .delta_seconds = 1.0 / 60.0 });
    try testing.expectEqualStrings("spsp", traceOf(&app));
}

test "a cycle between systems fails initialization with a diagnostic, and no system runs" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Trace, .{});
    try app.addPlugin(CyclePlugin);

    try testing.expectError(error.DependencyCycle, app.initialize());
    // A failed start is terminal: the app is stopped, the plugin is rolled back, and the cyclic schedule is gone.
    try testing.expectEqual(engine.AppState.stopped, app.state);
    try testing.expectError(error.UnknownSchedule, app.customScheduleSnapshot(testing.allocator, cycle_id));
    try testing.expectEqualStrings("", traceOf(&app));

    // The failure is logged under the `schedule` subsystem and names both the schedule and the error.
    var logged = false;
    var index: usize = 0;
    while (index < app.diagnostics.count()) : (index += 1) {
        const record = app.diagnostics.get(index).?;
        if (!std.mem.eql(u8, record.subsystem, "schedule")) continue;
        if (std.mem.indexOf(u8, record.message, "network.cycle") != null and
            std.mem.indexOf(u8, record.message, "DependencyCycle") != null) logged = true;
    }
    try testing.expect(logged);
}

test "tearing the plugin down removes the schedules and systems it owns" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try startApp(&app);

    var before = try app.customScheduleSnapshot(testing.allocator, prediction_id);
    defer before.deinit();
    // Systems are listed in registration order, so `network.predict` comes first even though it runs second.
    try testing.expectEqual(@as(usize, 2), before.systems.len);
    try testing.expectEqualStrings("network.predict", before.systems[0].name);
    try testing.expectEqualStrings("network.sample", before.systems[1].name);
    // Both systems carry the plugin's owner id, which is never the unowned id 0.
    try testing.expect(before.systems[0].owner_id != 0);
    try testing.expectEqual(before.systems[0].owner_id, before.systems[1].owner_id);

    // `tryShutdown` runs the plugin's stop hook, which removes every schedule and system the plugin owns.
    try app.tryShutdown();
    try testing.expectError(error.UnknownSchedule, app.customScheduleSnapshot(testing.allocator, prediction_id));
    try testing.expectError(error.UnknownSchedule, app.customScheduleSnapshot(testing.allocator, cycle_id));
}
