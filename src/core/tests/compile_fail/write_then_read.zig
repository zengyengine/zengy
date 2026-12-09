//! Compile-fail case: an exclusive write followed by a shared read of the same resource.
const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Score = struct { points: u32 = 0 };

fn system(a: sp.ResMut(Score), b: sp.Res(Score)) void {
    _ = a;
    _ = b;
}

test "a read may not overlap an earlier write" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
