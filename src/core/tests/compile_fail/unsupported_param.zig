//! Compile-fail case: a plain value is not a system parameter.
const std = @import("std");
const engine = @import("engine");

fn system(value: u32) void {
    _ = value;
}

test "plain values are rejected as system parameters" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
