const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");
const sp = engine.system_params;
const testing = std.testing;

const Missing = struct { value: u32 = 0 };
const Counter = struct { value: u32 = 0 };

fn needsResource(value: sp.Res(Missing)) void {
    _ = value;
}

const MissingMember = sp.Group(struct {
    present: sp.OptionalRes(u8),
    missing: sp.Res(Missing),
});

fn needsGroup(group: MissingMember) void {
    _ = group;
}

fn needsLocal(counter: sp.Local(Counter)) void {
    counter.get().value += 1;
}

// The Debug diagnostic writes one `std.log.debug` line that names the system and the parameter type.
// The test runner owns the log hook and prints nothing below `.warn`, so these tests do not assert the
// line itself. They pin what is observable: the typed errors, group behaviour, and the compile-time
// switch that keeps the diagnostic state out of release builds.

test "a missing resource fails the run with its typed error" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "diag.needs" }, needsResource);

    try testing.expectError(error.MissingSystemResource, app.tick(1.0 / 60.0));
}

test "a failing group member fails the run with the member's error" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "diag.group" }, needsGroup);

    try testing.expectError(error.MissingSystemResource, app.tick(1.0 / 60.0));
}

test "a local parameter registered without state fails with MissingLocalState" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    // A raw runner carries no state block, so the local parameter cannot be bound.
    try app.addSystem(.{ .name = "diag.local", .run = sp.runner(needsLocal) });

    try testing.expectError(error.MissingLocalState, app.tick(1.0 / 60.0));
}

test "a healthy typed system runs when its resource is present" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Missing, .{});
    try app.addTypedSystem(.{ .name = "diag.healthy" }, needsResource);

    try app.tick(1.0 / 60.0);
}

test "the debug system name is a string only in Debug builds and void otherwise" {
    // The field itself always exists; in release builds its type is `void`, so it occupies no storage.
    const debug_build = builtin.mode == .debug;
    const Name = @TypeOf(@as(engine.SystemContext, undefined).debug_system_name);
    try testing.expect(Name == engine.scheduler.DebugSystemName);
    try testing.expectEqual(debug_build, Name != void);
}
