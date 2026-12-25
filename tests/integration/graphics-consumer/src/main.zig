//! Proves that a clean Zig package can create a GPU render plugin from *only*
//! the SDK's public engine/graphics/prism module exports.
const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const prism = @import("prism");
const plugin = @import("plugin.zig");

const gpu = graphics.gpu;

fn provideGraphicsLifetimeCapability(_: *anyopaque) !void {}

fn graphicsModule() engine.Module {
    return .{
        .descriptor = .{
            .id = "graphics_consumer.graphics_lifetime",
            .version = "1.0.0",
            .provides_capabilities = &.{"engine.graphics.device/1"},
        },
        .build = provideGraphicsLifetimeCapability,
    };
}

pub fn main(_: std.process.Init) !void {}

test "external Zig consumer composes two graph-ordered GPU passes without private imports" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(plugin.Probe, .{});
    try app.registerModule(prism.module());
    try app.registerModule(graphicsModule());
    try app.addPlugin(plugin.ExternalRenderPlugin);
    try app.initialize();

    const service = app.resources.get(prism.PrismService).?;
    try std.testing.expectEqual(@as(usize, 2), service.extensions.gpu.count());
    try std.testing.expectEqual(prism.pass_kinds.table.len + 2, service.extensions.passes.?.passCount());

    var recorder = gpu.CommandRecorder.init(std.testing.allocator);
    defer recorder.deinit();
    var frame: graphics.frame.FrameInput = .{
        .device = undefined,
        .recorder = &recorder,
        .textures = undefined,
        .target = .{ .width = 80, .height = 80, .dpi_scale = 1, .color_format = .rgba8_unorm },
        .clear = .{},
        .draw_commands = &.{},
    };
    var ctx: prism.RenderExtensionContext = .{
        .point = .before_bloom,
        .view_id = prism.RenderViewId.invalid,
        .frame_epoch = 1,
        .frame = &frame,
        .scene_color = .{ .index = 1, .generation = 1 },
        .scene_color_format = .rgba16_float,
    };
    var cursor = service.extensions.gpu.begin();
    try std.testing.expectEqual(@as(usize, 2), try service.extensions.gpu.advance(service.extensions.passes.?, &cursor, "Bloom", &ctx));
    ctx.depth = .{ .index = 2, .generation = 1 };
    ctx.depth_format = .depth32_float;
    try service.recordPhase(.transparent, &ctx);
    try recorder.finish();

    const state = app.resources.get(plugin.Probe).?;
    try std.testing.expectEqualStrings("crq", state.events[0..state.count]);
    try std.testing.expectEqual(@as(u32, 1), service.phase_stats[@backingInt(prism.RenderPhase.transparent)].draws);
    // Compute pass (3 commands), graph render pass (3), transparent phase pass (4).
    try std.testing.expectEqual(@as(usize, 10), recorder.slice().len);

    app.shutdown();
    // Do not dereference `service` after shutdown: Prism releases it.
    try std.testing.expect(!app.resources.contains(prism.PrismService));
}
