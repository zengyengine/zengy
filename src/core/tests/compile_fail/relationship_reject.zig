//! Compile-fail case: a relationship asks for reject-on-despawn, which this slice does not implement.
const std = @import("std");
const engine = @import("engine");

const Guards = struct {
    pub const relationship = .{ .on_target_despawn = .reject };
};

test "reject despawn is rejected until it is implemented" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Guards);
}
