//! Compile-fail case: `Local` state must not be more aligned than the scheduler's state block.
const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Big = struct { value: u8 align(32) = 0 };

fn system(local: sp.Local(Big)) void {
    _ = local;
}

test "over-aligned local state is rejected" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
