//! Compile-fail case: two exclusive writes to the same resource in one signature.
const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Score = struct { points: u32 = 0 };

fn system(a: sp.ResMut(Score), b: sp.ResMut(Score)) void {
    _ = a;
    _ = b;
}

test "two exclusive writes to one resource are rejected" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
