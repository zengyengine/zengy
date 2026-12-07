//! Example 42: Multi-locale LocalizationTable switching, parameter interpolation, and fallback.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    var loc = try ui_core.localization.LocalizationTable.init(allocator, "en", "en");
    defer loc.deinit();
    try loc.setLocale("es");
    try loc.put("en", "status.ready", "System ready ({count} modules)");
    try loc.put("es", "status.ready", "Sistema listo ({count} modulos)");
    try loc.put("en", "action.apply", "Apply");

    const es_txt = try loc.format(allocator, "status.ready", &.{.{ .name = "count", .value = "5" }});
    defer allocator.free(es_txt);
    const fb_txt = try loc.format(allocator, "action.apply", &.{});
    defer allocator.free(fb_txt);

    try std.testing.expectEqualStrings("Sistema listo (5 modulos)", es_txt);
    try std.testing.expectEqualStrings("Apply", fb_txt);

    _ = try ctx.addLabel(null, "loc_status", es_txt, .{ .width = 300, .height = 28 });
    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
