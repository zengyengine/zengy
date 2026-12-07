//! Example 22: Text localization formatting, wrapping, and TextOverflow ellipsis.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    var loc = try ui_core.localization.LocalizationTable.init(allocator, "en", "en");
    defer loc.deinit();
    try loc.put("en", "greeting", "Welcome, {user}! {count} notifications pending.");

    const msg = try loc.format(allocator, "greeting", &.{
        .{ .name = "user", .value = "Alex" },
        .{ .name = "count", .value = "4" },
    });
    defer allocator.free(msg);

    _ = try ctx.addLabel(null, "welcome_lbl", msg, .{
        .width = 160,
        .height = 28,
        .text_overflow = .ellipsis,
    });

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
