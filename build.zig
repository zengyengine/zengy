// Build script for the Modular Zengy Engine.
//
// Targets:
// - `engine`: Minimal headless core SDK module (`src/engine.zig`)
// - `zengy`: Integrated SDK facade with validated headless/desktop bootstrap profiles
// - `headless-ecs`: Phase 1 standalone 1000-entity simulation (`zig build run-headless`)
// - `c_plugin`: Phase 3 pure C11 shared library plugin (`examples/plugins/native-c/plugin.c`)
// - Optional packages: `window`, `graphics`, `ui_core`, `ui_markup`,
//   `scripting_host`, `assets`, `scene`, `render_3d`
// - Application: `zengy-runtime` (`examples/runtimes/zengy-runtime/src/main.zig`)
// - `test`: Per-module test suites organized inside each module's `tests/` directory
//
// Layout: `build/modules.zig` (module graph), `build/examples.zig`, `build/tools.zig`,
// `build/apps.zig`, `build/tests.zig`.

const std = @import("std");
const modules = @import("build/modules.zig");
const official = @import("build/official_integrations.zig");
const examples = @import("build/examples.zig");
const tools = @import("build/tools.zig");
const apps = @import("build/apps.zig");
const tests = @import("build/tests.zig");
const docs = @import("build/docs.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const sdk_only = b.option(bool, "sdk-only", "Export SDK modules without maintainer tools, examples, tests, and runtime artifacts") orelse false;
    const mods = modules.create(b, target, optimize);
    if (sdk_only) return;
    const with_official = b.option(bool, "official-integrations", "Enable explicit maintainer integration examples and runtime composition") orelse false;
    const integrations: ?official.Integrations = if (with_official) official.create(b, target, optimize, mods) orelse return else null;
    const example_steps = examples.add(b, target, optimize, mods, integrations);
    tools.add(b, target, optimize, mods);
    apps.add(b, target, optimize, mods, integrations);
    tests.add(b, target, optimize, mods, example_steps, integrations);
    docs.add(b, mods);
}

/// Build a project-selected runtime from an SDK dependency and a caller-provided composition.
/// The caller must use the same target, optimize mode and profile as the SDK dependency.
pub fn createRuntime(b: *std.Build, sdk: *std.Build.Dependency, composition: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, desktop: bool) *std.Build.Step.Compile {
    const runtime_mod = b.createModule(.{
        .root_source_file = sdk.path(if (desktop) "examples/runtimes/zengy-runtime/src/main.zig" else "examples/runtimes/zengy-runtime/src/main_headless.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    runtime_mod.addImport("zengy", sdk.module("zengy"));
    runtime_mod.addImport("runtime_composition", composition);
    if (target.result.os.tag == .linux) runtime_mod.addRPathSpecial("$ORIGIN");
    if (target.result.os.tag == .macos) runtime_mod.addRPathSpecial("@loader_path");
    const runtime = b.addExecutable(.{ .name = "zengy-runtime", .root_module = runtime_mod });
    if (desktop and target.result.os.tag == .windows) {
        // Windows resolves SDL beside the executable. Reuse the SDK's pinned
        // SDL package instead of asking the consumer to locate a DLL manually.
        if (sdk.builder.lazyDependency("sdl3_win64", .{})) |sdl3| {
            const install_sdl = b.addInstallBinFile(sdl3.path("SDL3.dll"), "SDL3.dll");
            runtime.step.dependOn(&install_sdl.step);
            b.getInstallStep().dependOn(&install_sdl.step);
        }
    }
    return runtime;
}
