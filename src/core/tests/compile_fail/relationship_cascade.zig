//! Compile-fail case: a relationship asks for cascade despawn, which this slice does not implement.
const std = @import("std");
const engine = @import("engine");

const Owns = struct {
    pub const relationship = .{ .on_target_despawn = .cascade };
};

test "cascade despawn is rejected until it is implemented" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
}
