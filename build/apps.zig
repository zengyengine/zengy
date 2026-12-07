//! Application executable build definitions.

const std = @import("std");
const Modules = @import("modules.zig").Modules;
const Integrations = @import("official_integrations.zig").Integrations;

/// Adds the manifest-driven `zengy-runtime` executable.
pub fn add(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mods: Modules, integrations: ?Integrations) void {
    const runtime_mod = b.createModule(.{
        .root_source_file = b.path(if (mods.desktop_profile)
            "apps/runtime/src/main.zig"
        else
            "apps/runtime/src/main_headless.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    runtime_mod.addImport("zengy", mods.zengy_mod);
    const options = b.addOptions();
    options.addOption(bool, "official_integrations", integrations != null);
    runtime_mod.addOptions("runtime_features", options);
    if (integrations) |ext| {
        runtime_mod.addImport("scripting_python", ext.scripting_python_mod);
        runtime_mod.addImport("ui_markup", ext.ui_markup_mod);
    }
    if (mods.desktop_profile) {
        runtime_mod.addImport("engine", mods.engine_mod);
        runtime_mod.addImport("window", mods.window_mod);
        runtime_mod.addImport("window_sdl3", mods.window_sdl3_mod);
        runtime_mod.addImport("graphics", mods.graphics_mod);
        runtime_mod.addImport("physics", mods.physics_mod);
        runtime_mod.addImport("ui_core", mods.ui_core_mod);
        runtime_mod.addImport("scripting_host", mods.scripting_host_mod);
        runtime_mod.addImport("toml_format", mods.toml_format_mod);
    }
    if (target.result.os.tag == .linux) runtime_mod.addRPathSpecial("$ORIGIN");

    const runtime_exe = b.addExecutable(.{
        .name = "zengy-runtime",
        .root_module = runtime_mod,
    });
    const install_runtime = b.addInstallArtifact(runtime_exe, .{});
    const runtime_step = b.step("runtime", "Build and install only zengy-runtime");
    runtime_step.dependOn(&install_runtime.step);
    if (mods.desktop_profile and mods.wgpu_missing != null) {
        const fail = mods.wgpu_missing.?;
        runtime_exe.step.dependOn(&fail.step);
    } else {
        b.getInstallStep().dependOn(&install_runtime.step);
    }
}
