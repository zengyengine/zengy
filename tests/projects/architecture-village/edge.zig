//! Desktop Edge-profile consumer smoke test for the architecture-village project.
//!
//! This is a package-free managed-game module: it imports only the integrated SDK facade and exercises the
//! same ECS component registration and entity setup used by a small gameplay package. It intentionally does not
//! register or initialize window, renderer, scripting, or remote providers; hardware startup remains a separate
//! desktop integration check.

const std = @import("std");
const zengy = @import("zengy");

/// Minimal village health component used to prove the desktop game module can use core gameplay APIs.
pub const Health = struct {
    current: f32 = 100,
    maximum: f32 = 100,
};

/// Registers the project-owned game component without optional official packages.
pub fn register(app: *zengy.App) !void {
    _ = try app.registerComponent(Health);
}

test "Edge profile runs package-free village gameplay through the integrated SDK facade" {
    try std.testing.expectEqual(zengy.bootstrap.Profile.desktop, zengy.bootstrap.compiledProfile());

    var app = zengy.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try register(&app);

    const player = try app.world.spawn();
    try app.world.set(player, Health, .{ .current = 85, .maximum = 100 });
    try std.testing.expectEqual(@as(f32, 85), app.world.getConst(player, Health).?.current);
}
