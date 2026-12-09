//! Compile-fail case: a typed system must return `void` or an error union.
const std = @import("std");
const engine = @import("engine");

fn system() u32 {
    return 1;
}

test "typed systems may not return values" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
