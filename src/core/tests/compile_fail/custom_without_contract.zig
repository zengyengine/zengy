//! Compile-fail case: a custom parameter that has `fetch` but declares no `system_access`.
const std = @import("std");
const engine = @import("engine");

const Custom = struct {
    value: u32 = 0,

    pub fn fetch(ctx: *engine.scheduler.SystemContext) !Custom {
        _ = ctx;
        return .{};
    }
};

fn system(custom: Custom) void {
    _ = custom;
}

test "custom parameters must declare their access" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addTypedSystem(.{ .name = "bad" }, system);
}
