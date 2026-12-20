//! Compile-fail case: a group member declared as a pointer. Members live inside the group, which moves.
const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Position = struct { x: f32 = 0 };

fn system(group: *sp.Group(struct {
    query: *sp.Query(.{ .write = .{Position} }),
})) void {
    _ = group;
}

test "a group member may not be a pointer" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
