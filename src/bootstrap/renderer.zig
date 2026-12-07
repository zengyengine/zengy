//! Official desktop rendering composition.

const std = @import("std");
const engine = @import("engine");
const wgpu = @import("graphics_wgpu");
const draw_2d = @import("draw_2d");
const render_2d = @import("render_2d");
const gpu_3d = @import("gpu_3d");
const render_3d = @import("render_3d");
const prism = @import("prism");
const helios = @import("helios");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");
const gizmos = @import("gizmos");
const shapes = @import("shapes");
const dev_tools = @import("dev_tools");
const picking = @import("picking");
const profiles = @import("bootstrap_profiles");

/// Selects optional desktop rendering subsystems while keeping one wgpu device and draw pipeline.
pub const Config = profiles.RendererConfig;

fn toPrismViewSettings(rendering: profiles.RenderingOptions) prism.RenderViewSettings {
    return .{
        .anti_aliasing = switch (rendering.anti_aliasing) {
            .none => .none,
            .fxaa => .fxaa,
            .taa => .taa,
        },
        .resolution_scale = rendering.resolution_scale,
        .allow_fallback = rendering.allow_fallback,
    };
}

/// Registers the official desktop renderer and its selected optional frontends.
pub fn registerModules(app: *engine.App, config: Config, rendering: profiles.RenderingOptions) !void {
    try app.registerModule(wgpu.module());
    try app.registerModule(prism.module());
    try app.resources.insert(prism.RenderViewSettings, toPrismViewSettings(rendering));
    try app.registerModule(draw_2d.module());
    try app.registerModule(render_2d.module());
    try app.registerModule(gpu_3d.module());
    try app.registerModule(render_3d.module());

    if (config.ui) {
        try app.registerModule(ui_widgets.module());
        try app.registerModule(ui_plume.module());
    }
    if (config.helios) try app.registerModule(helios.module());
    if (config.editor_tools) {
        try app.registerModule(gizmos.module());
        try app.registerModule(shapes.module());
        try app.registerModule(dev_tools.module());
        try app.registerModule(picking.module());
    }
}

test "desktop renderer composes one device with optional UI and Helios" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try registerModules(&app, .{ .helios = true, .editor_tools = true }, .{});
    try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.graphics.wgpu").?);
    try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.render.prism").?);
    try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.render.helios").?);
    try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.ui.plume").?);
    try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.render.3d.gpu").?);
}

test "desktop renderer can omit optional UI and Helios modules" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try registerModules(&app, .{ .ui = false, .helios = false }, .{});
    try std.testing.expect(app.modules.getState("official.ui.plume") == null);
    try std.testing.expect(app.modules.getState("official.render.helios") == null);
    try std.testing.expect(app.modules.getState("official.render.prism") != null);
}

test "rendering options map to per-view settings" {
    const settings = toPrismViewSettings(.{ .anti_aliasing = .taa, .resolution_scale = 0.75, .allow_fallback = false });
    try std.testing.expectEqual(prism.AntiAliasingMode.taa, settings.anti_aliasing);
    try std.testing.expectEqual(@as(f32, 0.75), settings.resolution_scale);
    try std.testing.expect(!settings.allow_fallback);
}
