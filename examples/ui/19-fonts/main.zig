//! Example 19: FontRegistry registration with TTF bytes, font-aware measurement, and scaleForFontId.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

const SAMPLE_SANS_TTF = [_]u8{ 0x00, 0x01, 0x00, 0x00, 'S', 'A', 'N', 'S' };
const SAMPLE_MONO_TTF = [_]u8{ 0x00, 0x01, 0x00, 0x00, 'M', 'O', 'N', 'O' };

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    var font_reg = ui_core.fonts.FontRegistry.init(allocator);
    defer font_reg.deinit();

    const body_font = try font_reg.register(.{
        .name = "SansUI",
        .base_px = 16.0,
        .line_height = 1.4,
        .ttf_bytes = &SAMPLE_SANS_TTF,
        .copy_ttf_bytes = true,
    });
    const mono_font = try font_reg.register(.{
        .name = "MonoUI",
        .base_px = 14.0,
        .line_height = 1.3,
        .ttf_bytes = &SAMPLE_MONO_TTF,
        .copy_ttf_bytes = true,
    });
    ctx.rt.tree.setFontRegistry(&font_reg);

    const body_id = font_reg.fontIdFor(body_font);
    const mono_id = font_reg.fontIdFor(mono_font);
    try std.testing.expect(mono_id > body_id);
    try std.testing.expectEqualSlices(u8, &SAMPLE_SANS_TTF, font_reg.ttfBytesFor(body_id).?);
    try std.testing.expectEqualSlices(u8, &SAMPLE_MONO_TTF, font_reg.ttfBytesFor(mono_id).?);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), font_reg.scaleForFontId(body_id, 24.0), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), font_reg.scaleForFontId(mono_id, 21.0), 1e-5);

    const FontMeasure = struct {
        saw_body: bool = false,
        saw_mono: bool = false,
        body_id: u64,
        mono_id: u64,

        fn measure(raw_ctx: ?*anyopaque, font_id: u64, content: []const u8, scale: f32) f32 {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            if (font_id == self.body_id) self.saw_body = true;
            if (font_id == self.mono_id) self.saw_mono = true;
            const char_w: f32 = if (font_id == self.mono_id) 10.0 else 8.0;
            return @as(f32, @floatFromInt(content.len)) * char_w * scale;
        }
    };
    var fm: FontMeasure = .{ .body_id = body_id, .mono_id = mono_id };
    ctx.rt.tree.measure_text_ctx = &fm;
    ctx.rt.tree.measure_text_with_font_fn = FontMeasure.measure;

    const root = try ctx.addPanel(null, "font_root", .{ .direction = .row, .width = 600, .height = 200, .gap = 8 });
    const heading = try ctx.addLabel(root, "heading", "Typography Scale", .{
        .font_handle = body_font,
        .font_size_px = 24.0,
        .padding = 0,
    });
    const code_line = try ctx.addLabel(root, "code_line", "status: 200 OK", .{
        .font_handle = mono_font,
        .font_size_px = 21.0,
        .padding = 0,
    });

    ctx.step(1.0 / 60.0);
    try std.testing.expect(fm.saw_body);
    try std.testing.expect(fm.saw_mono);
    // 16 chars * 8.0 * (24/16 = 1.5) = 192.0; 14 chars * 10.0 * (21/14 = 1.5) = 210.0
    try std.testing.expectApproxEqAbs(@as(f32, 192.0), ctx.rt.tree.nodes.items[heading].layout.width, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 210.0), ctx.rt.tree.nodes.items[code_line].layout.width, 0.1);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
