//! Compile-fail case: a relation id longer than `relationships.max_id_len` bytes is rejected.
const std = @import("std");
const engine = @import("engine");

fn repeatX(comptime n: usize) []const u8 {
    comptime var text: []const u8 = "";
    inline for (0..n) |_| text = text ++ "x";
    return text;
}

const Owns = struct {
    pub const relationship = .{ .id = repeatX(engine.relationships.max_id_len + 1) };
};

test "an overlong relation id is rejected" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerRelationship(Owns);
}
