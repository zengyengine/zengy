//! Compile-fail case: a message reader and a writer of the same channel in one signature.
const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Hit = struct { damage: u32 = 0 };

fn system(reader: sp.MessageReader(Hit), writer: sp.MessageWriter(Hit)) void {
    _ = reader;
    _ = writer;
}

test "a reader and a writer of one channel may not share a system" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
