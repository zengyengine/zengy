const std = @import("std");
const zengy = @import("zengy");

/// Runs a single deterministic headless simulation step.
pub fn main(init: std.process.Init) !void {
    var app = zengy.App.init(init.gpa, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();

    try app.initialize();
    defer app.shutdown();
    try app.tick(1.0);
}

test "headless app initializes, ticks, and shuts down" {
    var app = zengy.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();

    try app.initialize();
    defer app.shutdown();
    try app.tick(1.0);
}
