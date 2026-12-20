//! Compile-fail case: a typed system must be a function, not a value.
const std = @import("std");
const engine = @import("engine");

test "a value is not a typed system" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, 5);
}
