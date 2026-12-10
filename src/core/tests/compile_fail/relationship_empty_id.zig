//! Compile-fail case: a relation id must not be empty, because an empty id cannot name a relation in saved data.
const std = @import("std");
const engine = @import("engine");

const Owns = struct {
    pub const relationship = .{ .id = "" };
};

test "an empty relation id is rejected" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
}
