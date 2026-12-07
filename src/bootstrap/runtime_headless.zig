//! Headless application composition, built without native graphics providers.

const std = @import("std");
const engine = @import("engine");
const default_plugins = @import("default_plugins");
const profile_config = @import("bootstrap_profiles");
const build_options = @import("build_options");

/// Profile requested by the application.
pub const Profile = profile_config.Profile;
/// Rendering defaults accepted for public API parity; unused by headless builds.
pub const RenderingOptions = profile_config.RenderingOptions;

/// Startup configuration validated before any module is registered.
pub const Config = struct {
    /// Selected profile. Headless is the only profile available in this SDK build.
    profile: Profile = compiledProfile(),
    /// Retained for source compatibility; headless builds cannot initialize desktop rendering.
    renderer: profile_config.RendererConfig = .{},
    /// Retained for API parity; headless builds do not create render views.
    rendering: profile_config.RenderingOptions = .{},
};

/// Returns the profile selected when this SDK module was built.
pub fn compiledProfile() Profile {
    return std.meta.stringToEnum(Profile, build_options.compiled_profile) orelse unreachable;
}

/// Checks that the requested profile is available in this SDK build.
pub fn validate(config: Config) !void {
    if (config.profile == .desktop or compiledProfile() != .headless) return error.DesktopProfileNotEnabled;
}

/// Registers the standard headless module bundle without SDL3 or wgpu.
pub fn registerModules(app: *engine.App, config: Config) !void {
    try validate(config);
    try default_plugins.registerDefaultModules(app);
}

test "headless build rejects desktop profile clearly" {
    try std.testing.expectError(error.DesktopProfileNotEnabled, validate(.{ .profile = .desktop }));
}

test "headless bootstrap initializes the standard bundle" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try registerModules(&app, .{});
    try app.initialize();
    try std.testing.expect(app.services.hasService("engine.window", 1));
    try std.testing.expect(app.services.hasService("engine.graphics.device", 1));
    try std.testing.expect(app.services.hasService("engine.prefab", 1));
    try std.testing.expect(app.services.hasService("engine.physics", 1));
}
