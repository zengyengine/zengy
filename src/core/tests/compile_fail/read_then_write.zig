//! Compile-fail case: a shared read followed by an exclusive write of the same resource.
const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Score = struct { points: u32 = 0 };

fn system(a: sp.Res(Score), b: sp.ResMut(Score)) void {
    _ = a;
    _ = b;
}

test "a write may not overlap an earlier read" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
