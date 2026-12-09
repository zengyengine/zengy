//! Compile-fail case: two members of one group access the same resource, one of them exclusively.
const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Score = struct { points: u32 = 0 };

fn system(group: *sp.Group(struct {
    writer: sp.ResMut(Score),
    reader: sp.Res(Score),
})) void {
    _ = group;
}

test "members of one group may not conflict" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
