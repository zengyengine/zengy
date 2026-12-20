//! Application executable build definitions.

const std = @import("std");
const Modules = @import("modules.zig").Modules;
const Integrations = @import("official_integrations.zig").Integrations;

/// Adds the manifest-driven `zengy-runtime` executable.
pub fn add(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mods: Modules, integrations: ?Integrations) void {
    const runtime_mod = b.createModule(.{
        .root_source_file = b.path(if (mods.desktop_profile)
            "examples/runtimes/zengy-runtime/src/main.zig"
        else
            "examples/runtimes/zengy-runtime/src/main_headless.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    runtime_mod.addImport("zengy", mods.zengy_mod);
    const composition_mod = b.createModule(.{
        .root_source_file = b.path(if (integrations != null)
            "tests/integration/official/runtime_composition.zig"
        else
            "examples/runtimes/zengy-runtime/src/empty_composition.zig"),
        .target = target,
        .optimize = optimize,
    });
    composition_mod.addImport("zengy", mods.zengy_mod);
    if (integrations) |ext| {
        composition_mod.addImport("scripting_python", ext.scripting_python_mod);
        composition_mod.addImport("ui_markup", ext.ui_markup_mod);
    }
    runtime_mod.addImport("runtime_composition", composition_mod);
    if (target.result.os.tag == .linux) runtime_mod.addRPathSpecial("$ORIGIN");

    const runtime_exe = b.addExecutable(.{
        .name = "zengy-runtime",
        .root_module = runtime_mod,
    });
    const install_runtime = b.addInstallArtifact(runtime_exe, .{});
    const runtime_step = b.step("runtime", "Build and install only zengy-runtime");
    runtime_step.dependOn(&install_runtime.step);
    if (mods.desktop_profile and target.result.os.tag == .windows) {
        // Keep the SDL loader next to desktop runtimes just like wgpu-native.
        // This is the same pinned dependency used by the Windows SDK build.
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3| {
            const install_sdl = b.addInstallBinFile(sdl3.path("SDL3.dll"), "SDL3.dll");
            runtime_step.dependOn(&install_sdl.step);
            b.getInstallStep().dependOn(&install_sdl.step);
        }
    }
    if (mods.desktop_profile and mods.wgpu_missing != null) {
        const fail = mods.wgpu_missing.?;
        runtime_exe.step.dependOn(&fail.step);
    } else {
        b.getInstallStep().dependOn(&install_runtime.step);
    }
}
