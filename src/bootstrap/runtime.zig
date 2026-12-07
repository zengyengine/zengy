//! Official application composition for the integrated SDK.

const std = @import("std");
const engine = @import("engine");
const default_plugins = @import("default_plugins");
const rendering = @import("bootstrap_renderer");
const window_sdl3 = @import("window_sdl3");
const input = @import("input");
const input_haptics = @import("input_haptics");
const input_sdl3 = @import("input_sdl3");
const profile_config = @import("bootstrap_profiles");
const build_options = @import("build_options");

/// Profile requested by the application.
pub const Profile = profile_config.Profile;
/// Rendering defaults applied to newly created desktop views.
pub const RenderingOptions = profile_config.RenderingOptions;

/// Startup configuration validated before any module is registered.
pub const Config = struct {
    /// Selected profile. Defaults to the profile configured with `-Dzengy-profile`.
    profile: Profile = compiledProfile(),
    /// Desktop renderer composition and optional frontends.
    renderer: rendering.Config = .{},
    /// Default quality options copied into Prism views created by the desktop renderer.
    rendering: profile_config.RenderingOptions = .{},
};

/// Desktop renderer configuration accepted by `Config.renderer`.
pub const RendererConfig = rendering.Config;

/// Returns the profile selected when this SDK module was built.
pub fn compiledProfile() Profile {
    return std.meta.stringToEnum(Profile, build_options.compiled_profile) orelse unreachable;
}

/// Checks that the requested profile is available in this SDK build.
pub fn validate(config: Config) !void {
    if (config.profile == .desktop and compiledProfile() != .desktop) {
        return error.DesktopProfileNotEnabled;
    }
}

/// Registers the official module composition for the selected profile.
///
/// Desktop composition preserves the existing visual-3d provider set. Headless
/// composition uses the standard optional module bundle and never initializes SDL3 or wgpu.
pub fn registerModules(app: *engine.App, config: Config) !void {
    try validate(config);
    if (compiledProfile() == .headless) {
        return default_plugins.registerDefaultModules(app);
    }
    switch (config.profile) {
        .headless => try default_plugins.registerDefaultModules(app),
        .desktop => {
            try app.registerModule(window_sdl3.module());
            try app.registerModule(input_haptics.module());
            try app.registerModule(input.module());
            try app.registerModule(input_sdl3.module());
            try default_plugins.registerSimulationModules(app);
            try rendering.registerModules(app, config.renderer, config.rendering);
        },
    }
}

test "desktop bootstrap registers canonical input modules" {
    if (compiledProfile() == .desktop) {
        var app = engine.App.init(std.testing.allocator, .{});
        defer app.deinit();
        try registerModules(&app, .{ .profile = .desktop });
        try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.input").?);
        try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.input.sdl3").?);
        try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.input.haptics").?);
        try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.graphics.wgpu").?);
        try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.render.prism").?);
        try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.ui.plume").?);
        try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.prefab").?);
        try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.physics").?);
        try std.testing.expectEqual(engine.module_registry.ModuleLifecycleState.discovered, app.modules.getState("official.scene").?);
    }
}

test "desktop bootstrap honors renderer feature configuration" {
    if (compiledProfile() == .desktop) {
        var app = engine.App.init(std.testing.allocator, .{});
        defer app.deinit();
        try registerModules(&app, .{ .profile = .desktop, .renderer = .{ .ui = false, .helios = false } });
        try std.testing.expect(app.modules.getState("official.graphics.wgpu") != null);
        try std.testing.expect(app.modules.getState("official.render.prism") != null);
        try std.testing.expect(app.modules.getState("official.render.helios") == null);
        try std.testing.expect(app.modules.getState("official.ui.plume") == null);
    }
}

test "headless build rejects desktop profile clearly" {
    if (compiledProfile() == .headless) {
        try @import("std").testing.expectError(error.DesktopProfileNotEnabled, validate(.{ .profile = .desktop }));
    }
}

test "headless bootstrap initializes the standard bundle" {
    if (compiledProfile() == .headless) {
        var app = engine.App.init(std.testing.allocator, .{});
        defer app.deinit();
        try registerModules(&app, .{});
        try app.initialize();
        try std.testing.expect(app.services.hasService("engine.window", 1));
        try std.testing.expect(app.services.hasService("engine.graphics.device", 1));
        try std.testing.expect(app.services.hasService("engine.prefab", 1));
        try std.testing.expect(app.services.hasService("engine.physics", 1));
    }
}
