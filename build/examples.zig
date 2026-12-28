//! Example executables and their `run-*` steps (headless, C ABI plugin, playground, visual demos, capture harness).

const std = @import("std");
const Modules = @import("modules.zig").Modules;
const Integrations = @import("official_integrations.zig").Integrations;

/// Build pieces other build files depend on.
pub const Result = struct {
    install_c_plugin: *std.Build.Step.InstallArtifact,
    install_c_physics_plugins: *std.Build.Step,
    capture_check_step: *std.Build.Step,
    plugin_example_test_steps: [3]*std.Build.Step,
    ui_examples_test_step: ?*std.Build.Step,
    /// Runs the assertion-checked village navigation smoke; null unless official integrations are enabled.
    village_smoke_step: ?*std.Build.Step,
};

/// Creates a run step for a visual example: uses the installed `.exe` on Windows (so DLLs
/// sit beside it) and `addRunArtifact` on POSIX (which forwards library search paths).
fn addVisualRun(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    exe: *std.Build.Step.Compile,
    wgpu_missing: ?*std.Build.Step.Fail,
) *std.Build.Step.Run {
    const run = if (target.result.os.tag == .windows) blk: {
        // Run the installed copy on Windows so SDL3.dll and wgpu_native.dll sit beside the binary.
        const cmd = b.addSystemCommand(&.{b.fmt("zig-out/bin/{s}.exe", .{exe.name})});
        cmd.step.dependOn(b.getInstallStep());
        break :blk cmd;
    } else b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    if (wgpu_missing) |fail| run.step.dependOn(&fail.step);
    return run;
}

/// Adds all examples. Returns the pieces the test suite depends on.
pub fn add(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mods: Modules, integrations: ?Integrations) Result {
    const engine_mod = mods.engine_mod;
    const window_mod = mods.window_mod;
    const graphics_mod = mods.graphics_mod;
    const ui_core_mod = mods.ui_core_mod;
    const ui_widgets_mod = mods.ui_widgets_mod;
    const ui_plume_mod = mods.ui_plume_mod;
    const scripting_host_mod = mods.scripting_host_mod;
    const assets_mod = mods.assets_mod;
    const scene_mod = mods.scene_mod;
    const physics_mod = mods.physics_mod;
    const testing_sdk_mod = mods.testing_sdk_mod;
    const input_mod = mods.input_mod;
    const input_haptics_mod = mods.input_haptics_mod;
    const camera_mod = mods.camera_mod;
    const state_mod = mods.state_mod;
    const audio_mod = mods.audio_mod;
    const render_3d_mod = mods.render_3d_mod;
    const gizmos_mod = mods.gizmos_mod;
    const shapes_mod = mods.shapes_mod;
    const dev_tools_mod = mods.dev_tools_mod;
    const window_sdl3_mod = mods.window_sdl3_mod;
    const input_sdl3_mod = mods.input_sdl3_mod;
    const audio_zaudio_mod = mods.audio_zaudio_mod;
    const render_2d_mod = mods.render_2d_mod;
    const prism_mod = mods.prism_mod;
    const helios_mod = mods.helios_mod;
    const draw_2d_mod = mods.draw_2d_mod;
    const gpu_3d_mod = mods.gpu_3d_mod;
    const wgpu_gpu_mod = mods.wgpu_gpu_mod;
    const graphics_wgpu_mod = mods.graphics_wgpu_mod;
    const wgpu_root = mods.wgpu_root;
    const wgpu_present = mods.wgpu_present;
    const wgpu_missing = mods.wgpu_missing;
    const wgpu_examples_step = b.step("build-wgpu-examples", "Install the examples that run on the wgpu stack");

    var village_smoke_step: ?*std.Build.Step = null;
    if (integrations) |ext| {
        const recast_dep = ext.navigation_dep.builder.dependency("zrecast", .{ .target = target, .optimize = optimize });
        const village_navigation_mod = b.createModule(.{
            .root_source_file = ext.navigation_dep.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
        });
        village_navigation_mod.addImport("engine", engine_mod);
        village_navigation_mod.addImport("zengy", mods.zengy_mod);
        village_navigation_mod.addImport("character", ext.character_mod);
        village_navigation_mod.addImport("zrecast", recast_dep.module("zrecast"));
        const village_mod = b.createModule(.{
            .root_source_file = b.path("examples/navigation/village.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
        });
        village_mod.addImport("engine", engine_mod);
        village_mod.addImport("zengy", mods.zengy_mod);
        village_mod.addImport("character", ext.character_mod);
        village_mod.addImport("navigation_recast", village_navigation_mod);
        const village_exe = b.addExecutable(.{ .name = "village", .root_module = village_mod });
        const run_village = b.addRunArtifact(village_exe);
        const run_village_step = b.step("run-village", "Run the headless village navigation example and assert its outcome");
        run_village_step.dependOn(&run_village.step);
        village_smoke_step = run_village_step;
    }

    const fog_of_war_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/fog-of-war/plugin.zig"),
        .target = target,
        .optimize = optimize,
    });
    fog_of_war_mod.addImport("engine", engine_mod);
    fog_of_war_mod.addImport("graphics", graphics_mod);
    fog_of_war_mod.addImport("prism", prism_mod);

    // GPU-first, standalone visual plugin: compute simulation + HDR instanced render.
    const vfx_lab_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/vfx-lab/plugin.zig"),
        .target = target,
        .optimize = optimize,
    });
    vfx_lab_mod.addImport("engine", engine_mod);
    vfx_lab_mod.addImport("graphics", graphics_mod);
    vfx_lab_mod.addImport("prism", prism_mod);
    const effects_gallery_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/effects-gallery/plugin.zig"),
        .target = target,
        .optimize = optimize,
    });
    effects_gallery_mod.addImport("engine", engine_mod);
    effects_gallery_mod.addImport("graphics", graphics_mod);
    effects_gallery_mod.addImport("prism", prism_mod);

    const advanced_navigation_tests = addHeadlessPluginExample(
        b,
        target,
        optimize,
        engine_mod,
        "advanced-navigation",
        "examples/plugins/advanced-navigation/main.zig",
        "run-advanced-navigation",
        "test-advanced-navigation",
    );
    const occlusion_fade_tests = addOcclusionFadeExample(
        b,
        target,
        optimize,
        engine_mod,
        camera_mod,
        render_3d_mod,
    );
    const procedural_world_tests = addHeadlessPluginExample(
        b,
        target,
        optimize,
        engine_mod,
        "procedural-world",
        "examples/plugins/procedural-world/main.zig",
        "run-procedural-world",
        "test-procedural-world",
    );

    // Headless public consumer example for action mappings and fixed-tick input.
    const input_actions_mod = b.createModule(.{
        .root_source_file = b.path("examples/input-actions/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    input_actions_mod.addImport("input", input_mod);
    input_actions_mod.addImport("window", window_mod);
    const input_actions_exe = b.addExecutable(.{
        .name = "input-actions",
        .root_module = input_actions_mod,
    });
    b.installArtifact(input_actions_exe);
    const input_actions_run = b.addRunArtifact(input_actions_exe);
    const input_actions_step = b.step("run-input-actions", "Run the headless input actions consumer example");
    input_actions_step.dependOn(&input_actions_run.step);

    // Headless ECS example (Phase 1 gate)
    const headless_mod = b.createModule(.{
        .root_source_file = b.path("examples/headless-ecs/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    headless_mod.addImport("engine", engine_mod);

    const headless_exe = b.addExecutable(.{
        .name = "headless-ecs",
        .root_module = headless_mod,
    });
    b.installArtifact(headless_exe);

    const run_headless = b.addRunArtifact(headless_exe);
    const run_headless_step = b.step("run-headless", "Run the headless ECS example (1000 entities)");
    run_headless_step.dependOn(&run_headless.step);

    // Metrics, profiling and inspection of a headless app.
    const observability_example_mod = b.createModule(.{
        .root_source_file = b.path("examples/observability/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    observability_example_mod.addImport("engine", engine_mod);
    observability_example_mod.addImport("observability", mods.observability_mod);
    const observability_exe = b.addExecutable(.{ .name = "observability", .root_module = observability_example_mod });
    b.installArtifact(observability_exe);
    const run_observability = b.addRunArtifact(observability_exe);
    run_observability.addPassthruArgs();
    const run_observability_step = b.step("run-observability", "Run the headless metrics and profiling example");
    run_observability_step.dependOn(&run_observability.step);

    // Native reflection example (A01): declarations, validated patches and the versioned codec.
    const reflection_mod = b.createModule(.{
        .root_source_file = b.path("examples/reflection/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    reflection_mod.addImport("engine", engine_mod);

    const reflection_exe = b.addExecutable(.{
        .name = "reflection",
        .root_module = reflection_mod,
    });
    b.installArtifact(reflection_exe);

    const run_reflection = b.addRunArtifact(reflection_exe);
    const run_reflection_step = b.step("run-reflection", "Run the headless native reflection example");
    run_reflection_step.dependOn(&run_reflection.step);

    // Typed system parameters (A02): queries, resources, commands, local state and messages.
    const typed_systems_mod = b.createModule(.{
        .root_source_file = b.path("examples/typed-systems/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    typed_systems_mod.addImport("engine", engine_mod);

    const typed_systems_exe = b.addExecutable(.{
        .name = "typed-systems",
        .root_module = typed_systems_mod,
    });
    b.installArtifact(typed_systems_exe);

    const run_typed_systems = b.addRunArtifact(typed_systems_exe);
    const run_typed_systems_step = b.step("run-typed-systems", "Run the headless typed system parameters example");
    run_typed_systems_step.dependOn(&run_typed_systems.step);

    // Headless physics verification scenes (free-fall, explosion plugin, spatial queries)
    const physics_scenes_mod = b.createModule(.{
        .root_source_file = b.path("examples/physics/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    physics_scenes_mod.addImport("engine", engine_mod);
    physics_scenes_mod.addImport("scene", scene_mod);
    physics_scenes_mod.addImport("physics", physics_mod);
    const physics_scenes_exe = b.addExecutable(.{
        .name = "physics-scenes",
        .root_module = physics_scenes_mod,
    });
    b.installArtifact(physics_scenes_exe);
    const run_physics_scenes = b.addRunArtifact(physics_scenes_exe);
    b.step("run-physics-scenes", "Run the headless physics verification scenes").dependOn(&run_physics_scenes.step);

    const physics_scenes_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/physics/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    physics_scenes_test_mod.addImport("engine", engine_mod);
    physics_scenes_test_mod.addImport("scene", scene_mod);
    physics_scenes_test_mod.addImport("physics", physics_mod);
    const physics_scenes_tests = b.addTest(.{ .root_module = physics_scenes_test_mod });
    const run_physics_scenes_tests = b.addRunArtifact(physics_scenes_tests);
    b.step("test-physics-scenes", "Run the headless physics scene tests").dependOn(&run_physics_scenes_tests.step);

    // Composable gameplay plugin proof: attributes, inventory, navigation, and framework.
    const gameplay_plugins_mod = b.createModule(.{
        .root_source_file = b.path("examples/gameplay-plugins/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    gameplay_plugins_mod.addImport("engine", engine_mod);
    const gameplay_plugin_api_mod = b.createModule(.{
        .root_source_file = b.path("examples/gameplay-plugins/plugins.zig"),
        .target = target,
        .optimize = optimize,
    });
    gameplay_plugin_api_mod.addImport("engine", engine_mod);
    gameplay_plugins_mod.addImport("gameplay_plugins", gameplay_plugin_api_mod);
    const gameplay_plugins_exe = b.addExecutable(.{
        .name = "gameplay-plugins",
        .root_module = gameplay_plugins_mod,
    });
    b.installArtifact(gameplay_plugins_exe);
    const run_gameplay_plugins = b.addRunArtifact(gameplay_plugins_exe);
    const run_gameplay_plugins_step = b.step("run-gameplay-plugins", "Run the headless gameplay plugin composition example");
    run_gameplay_plugins_step.dependOn(&run_gameplay_plugins.step);

    const gameplay_plugins_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/gameplay-plugins/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    gameplay_plugins_test_mod.addImport("engine", engine_mod);
    gameplay_plugins_test_mod.addImport("gameplay_plugins", gameplay_plugin_api_mod);
    const gameplay_plugins_tests = b.addTest(.{ .root_module = gameplay_plugins_test_mod });
    const run_gameplay_plugins_tests = b.addRunArtifact(gameplay_plugins_tests);
    const test_gameplay_plugins_step = b.step("test-gameplay-plugins", "Run headless gameplay plugin tests");
    test_gameplay_plugins_step.dependOn(&run_gameplay_plugins_tests.step);

    // Top-down consumer reuses the gameplay plugins independently of the RTS framework.
    const topdown_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/top-down-game/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    topdown_mod.addImport("engine", engine_mod);
    topdown_mod.addImport("gameplay_plugins", gameplay_plugin_api_mod);
    const topdown_exe = b.addExecutable(.{ .name = "top-down-game", .root_module = topdown_mod });
    b.installArtifact(topdown_exe);
    const run_topdown = b.addRunArtifact(topdown_exe);
    const run_topdown_step = b.step("run-top-down-game", "Run the top-down gameplay plugin reuse example");
    run_topdown_step.dependOn(&run_topdown.step);

    const topdown_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/top-down-game/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    topdown_test_mod.addImport("engine", engine_mod);
    topdown_test_mod.addImport("gameplay_plugins", gameplay_plugin_api_mod);
    const topdown_tests = b.addTest(.{ .root_module = topdown_test_mod });
    const run_topdown_tests = b.addRunArtifact(topdown_tests);
    const test_topdown_step = b.step("test-top-down-game", "Test independent top-down gameplay plugin composition");
    test_topdown_step.dependOn(&run_topdown_tests.step);

    // RTS composition proof replaces an orders system and reuses the gameplay plugins.
    const rts_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/rts-foundation/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    rts_mod.addImport("engine", engine_mod);
    rts_mod.addImport("gameplay_plugins", gameplay_plugin_api_mod);
    const rts_exe = b.addExecutable(.{ .name = "rts-foundation", .root_module = rts_mod });
    b.installArtifact(rts_exe);
    const run_rts = b.addRunArtifact(rts_exe);
    const run_rts_step = b.step("run-rts-foundation", "Run the headless RTS plugin composition example");
    run_rts_step.dependOn(&run_rts.step);

    const rts_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/rts-foundation/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    rts_test_mod.addImport("engine", engine_mod);
    rts_test_mod.addImport("gameplay_plugins", gameplay_plugin_api_mod);
    const rts_tests = b.addTest(.{ .root_module = rts_test_mod });
    const run_rts_tests = b.addRunArtifact(rts_tests);
    const test_rts_step = b.step("test-rts-foundation", "Test RTS framework composition and system replacement");
    test_rts_step.dependOn(&run_rts_tests.step);

    // Pure C ABI example plugin (Phase 3 gate)
    const c_plugin_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_plugin_mod.addIncludePath(b.path("include"));
    c_plugin_mod.addCSourceFile(.{
        .file = b.path("examples/plugins/native-c/plugin.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });

    const c_plugin = b.addLibrary(.{
        .name = "c_plugin",
        .linkage = .dynamic,
        .root_module = c_plugin_mod,
    });
    const install_c_plugin = b.addInstallArtifact(c_plugin, .{});

    // C11 physics consumer plugin (`engine.physics.c_api/1`)
    const c_physics_consumer_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_physics_consumer_mod.addIncludePath(b.path("include"));
    c_physics_consumer_mod.addCSourceFile(.{
        .file = b.path("examples/physics/c_consumer_plugin.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const c_physics_consumer = b.addLibrary(.{
        .name = "c_physics_consumer",
        .linkage = .dynamic,
        .root_module = c_physics_consumer_mod,
    });
    const install_c_physics_consumer = b.addInstallArtifact(c_physics_consumer, .{});

    // C11 dynamic physics backend template (`engine.physics.backend/5`)
    const c_physics_backend_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_physics_backend_mod.addIncludePath(b.path("include"));
    c_physics_backend_mod.addCSourceFile(.{
        .file = b.path("sdk/physics/templates/dynamic-backend/dynamic_backend.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    const c_physics_backend = b.addLibrary(.{
        .name = "c_physics_backend_template",
        .linkage = .dynamic,
        .root_module = c_physics_backend_mod,
    });
    const install_c_physics_backend = b.addInstallArtifact(c_physics_backend, .{});

    const install_c_physics_plugins = b.step("install-c-physics-plugins", "Build and install C11 physics example/template plugins");
    install_c_physics_plugins.dependOn(&install_c_physics_consumer.step);
    install_c_physics_plugins.dependOn(&install_c_physics_backend.step);

    if (integrations) |ext| {
        // Integrated Playground example (`examples/playground`)
        const playground_mod = b.createModule(.{
            .root_source_file = b.path("examples/playground/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        playground_mod.addImport("engine", engine_mod);
        playground_mod.addImport("window", window_mod);
        playground_mod.addImport("graphics", graphics_mod);
        playground_mod.addImport("ui_core", ui_core_mod);
        playground_mod.addImport("ui_markup", ext.ui_markup_mod);
        playground_mod.addImport("scripting_host", scripting_host_mod);
        playground_mod.addImport("assets", assets_mod);
        playground_mod.addImport("scene", scene_mod);
        playground_mod.addImport("camera", camera_mod);
        playground_mod.addImport("render_3d", render_3d_mod);

        const playground_exe = b.addExecutable(.{
            .name = "playground",
            .root_module = playground_mod,
        });
        b.installArtifact(playground_exe);

        const run_playground = b.addRunArtifact(playground_exe);
        run_playground.step.dependOn(&install_c_plugin.step);
        const run_playground_step = b.step("run-playground", "Run the integrated engine playground");
        run_playground_step.dependOn(&run_playground.step);
    }

    // Visual hello (D1): native SDL3 window, input and DPI. Run with `zig build run-visual-hello`.
    const visual_hello_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-hello/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_hello_mod.addImport("engine", engine_mod);
    visual_hello_mod.addImport("window_sdl3", window_sdl3_mod);

    const visual_hello_exe = b.addExecutable(.{
        .name = "visual-hello",
        .root_module = visual_hello_mod,
    });
    if (wgpu_missing) |fail| visual_hello_exe.step.dependOn(&fail.step) else b.installArtifact(visual_hello_exe);

    // The SDL3 runtime DLL must sit next to the executable in zig-out/bin when present.
    // Windows x64: the SDL3 runtime DLL comes from the pinned official release (`sdl3_win64` in build.zig.zon),
    // fetched on demand and installed next to the executables. Other targets link the system SDL3.
    if (target.result.os.tag == .windows and target.result.cpu.arch == .x86_64) {
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            const install_sdl3_dll = b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll");
            b.getInstallStep().dependOn(&install_sdl3_dll.step);
        }
    }
    const run_visual_hello = addVisualRun(b, target, visual_hello_exe, wgpu_missing);
    const run_visual_hello_step = b.step("run-visual-hello", "Open the native SDL3 hello window (D1)");
    run_visual_hello_step.dependOn(&run_visual_hello.step);

    // 2D platformer game example (`examples/platformer-2d`).
    const platformer_mod = b.createModule(.{
        .root_source_file = b.path("examples/platformer-2d/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    platformer_mod.addImport("engine", engine_mod);
    platformer_mod.addImport("window_sdl3", window_sdl3_mod);
    platformer_mod.addImport("sdl3_c", window_sdl3_mod.import_table.get("sdl3_c").?);
    platformer_mod.addImport("toml_format", mods.toml_format_mod);
    platformer_mod.addImport("scripting_host", scripting_host_mod);
    const platformer_exe = b.addExecutable(.{
        .name = "platformer-2d",
        .root_module = platformer_mod,
    });
    const run_platformer = b.addRunArtifact(platformer_exe);
    run_platformer.setCwd(b.path("examples/platformer-2d"));
    run_platformer.addPassthruArgs();
    b.step("run-platformer-2d", "Play the 2D platformer game example").dependOn(&run_platformer.step);

    // 3D top-down survival game example (`examples/topdown-3d`).
    if (mods.desktop_profile) {
        const topdown_3d_mod = b.createModule(.{
            .root_source_file = b.path("examples/topdown-3d/src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        topdown_3d_mod.addImport("zengy", mods.zengy_mod);
        topdown_3d_mod.addImport("engine", engine_mod);
        topdown_3d_mod.addImport("window", window_mod);
        topdown_3d_mod.addImport("window_sdl3", window_sdl3_mod);
        topdown_3d_mod.addImport("graphics", graphics_mod);
        topdown_3d_mod.addImport("draw_2d", draw_2d_mod);
        topdown_3d_mod.addImport("ui_core", mods.ui_core_mod);
        topdown_3d_mod.addImport("ui_widgets", ui_widgets_mod);
        topdown_3d_mod.addImport("ui_plume", ui_plume_mod);
        topdown_3d_mod.addImport("gpu_3d", gpu_3d_mod);
        topdown_3d_mod.addImport("camera", camera_mod);
        topdown_3d_mod.addImport("render_3d", render_3d_mod);
        topdown_3d_mod.addImport("toml_format", mods.toml_format_mod);
        topdown_3d_mod.addImport("scripting_host", scripting_host_mod);
        if (wgpu_present) {
            topdown_3d_mod.addRPathSpecial("../../.deps/wgpu-native/lib");
            if (target.result.os.tag == .macos) topdown_3d_mod.addRPathSpecial("@executable_path/../../../.deps/wgpu-native/lib");
            if (target.result.os.tag == .linux) topdown_3d_mod.addRPathSpecial("$ORIGIN/../../../.deps/wgpu-native/lib");
        }
        const topdown_3d_exe = b.addExecutable(.{
            .name = "topdown-3d",
            .root_module = topdown_3d_mod,
        });
        const run_topdown_3d = addVisualRun(b, target, topdown_3d_exe, wgpu_missing);
        run_topdown_3d.setCwd(b.path("examples/topdown-3d"));
        run_topdown_3d.addPassthruArgs();
        b.step("run-topdown-3d", "Play the 3D top-down survival game example").dependOn(&run_topdown_3d.step);
    } else {
        const need_desktop = b.addFail("run-topdown-3d requires -Dzengy-profile=desktop from the repo root (or run `zig build run` inside examples/topdown-3d).");
        b.step("run-topdown-3d", "Play the 3D top-down survival game example (requires -Dzengy-profile=desktop)").dependOn(&need_desktop.step);
    }

    // Real-GPU conformance tests. Kept out of the default `test` step, which must run without a GPU.
    const gpu_test_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/gpu/wgpu/tests/all_gpu_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gpu_test_mod.addImport("graphics", graphics_mod);
    gpu_test_mod.addImport("prism", prism_mod);
    gpu_test_mod.addImport("wgpu_gpu", wgpu_gpu_mod);
    gpu_test_mod.addImport("draw_2d", draw_2d_mod);
    gpu_test_mod.addImport("gpu_3d", gpu_3d_mod);
    gpu_test_mod.addImport("gizmos", gizmos_mod);
    gpu_test_mod.addImport("render_3d", render_3d_mod);
    gpu_test_mod.addImport("engine", engine_mod);
    gpu_test_mod.addImport("window_sdl3", window_sdl3_mod);
    gpu_test_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    gpu_test_mod.addAnonymousImport("screen_transport_composite_fs.wgsl", .{ .root_source_file = b.path("src/renderer/render_3d/gpu/shaders/screen_transport_composite_fs.wgsl") });
    const gpu_tests = b.addTest(.{ .root_module = gpu_test_mod });
    const gpu_test_step = b.step("test-wgpu-gpu", "Run wgpu GpuDevice conformance tests on a real adapter");
    // On Windows the loader needs SDL3.dll and wgpu_native.dll beside the executable, so run an
    // installed copy (the cache copy fails with 0xC0000135 / exit 53), like `run-visual-hello`.
    const wgpu_dll = b.addInstallBinFile(.{ .cwd_relative = b.pathJoin(&.{ wgpu_root, "lib", "wgpu_native.dll" }) }, "wgpu_native.dll");
    if (wgpu_present and target.result.os.tag == .windows) b.getInstallStep().dependOn(&wgpu_dll.step);
    if (target.result.os.tag == .windows) {
        const install_gpu_tests = b.addInstallArtifact(gpu_tests, .{ .dest_sub_path = "wgpu-gpu-tests.exe" });
        const run_gpu_tests = b.addSystemCommand(&.{"zig-out/bin/wgpu-gpu-tests.exe"});
        run_gpu_tests.setCwd(b.path("."));
        run_gpu_tests.step.dependOn(&install_gpu_tests.step);
        run_gpu_tests.step.dependOn(&wgpu_dll.step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            const install_sdl = b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll");
            run_gpu_tests.step.dependOn(&install_sdl.step);
        }
        gpu_test_step.dependOn(&run_gpu_tests.step);
    } else {
        gpu_test_step.dependOn(&b.addRunArtifact(gpu_tests).step);
    }

    // Example-rooted GPU integration test for the Fog of War plugin and public extension contract.
    const fog_gpu_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/fog-of-war/gpu_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    fog_gpu_test_mod.addImport("engine", engine_mod);
    fog_gpu_test_mod.addImport("graphics", graphics_mod);
    fog_gpu_test_mod.addImport("prism", prism_mod);
    fog_gpu_test_mod.addImport("wgpu_gpu", wgpu_gpu_mod);
    fog_gpu_test_mod.addImport("gpu_3d", gpu_3d_mod);
    fog_gpu_test_mod.addImport("render_3d", render_3d_mod);
    fog_gpu_test_mod.addImport("fog_of_war", fog_of_war_mod);
    const fog_gpu_tests = b.addTest(.{ .root_module = fog_gpu_test_mod });
    const fog_gpu_test_step = b.step("test-fog-of-war-gpu", "Run the Fog of War Prism integration test on a real adapter");
    if (target.result.os.tag == .windows) {
        const install_fog_gpu_tests = b.addInstallArtifact(fog_gpu_tests, .{ .dest_sub_path = "fog-of-war-gpu-tests.exe" });
        const run_fog_gpu_tests = b.addSystemCommand(&.{"zig-out/bin/fog-of-war-gpu-tests.exe"});
        run_fog_gpu_tests.setCwd(b.path("."));
        run_fog_gpu_tests.step.dependOn(&install_fog_gpu_tests.step);
        run_fog_gpu_tests.step.dependOn(&wgpu_dll.step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            const install_sdl = b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll");
            run_fog_gpu_tests.step.dependOn(&install_sdl.step);
        }
        fog_gpu_test_step.dependOn(&run_fog_gpu_tests.step);
    } else {
        fog_gpu_test_step.dependOn(&b.addRunArtifact(fog_gpu_tests).step);
    }
    gpu_test_step.dependOn(fog_gpu_test_step);
    // Real-adapter integration test for external compute + HDR instancing.
    const vfx_gpu_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/vfx-lab/gpu_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    vfx_gpu_test_mod.addImport("engine", engine_mod);
    vfx_gpu_test_mod.addImport("graphics", graphics_mod);
    vfx_gpu_test_mod.addImport("prism", prism_mod);
    vfx_gpu_test_mod.addImport("wgpu_gpu", wgpu_gpu_mod);
    vfx_gpu_test_mod.addImport("gpu_3d", gpu_3d_mod);
    vfx_gpu_test_mod.addImport("render_3d", render_3d_mod);
    vfx_gpu_test_mod.addImport("vfx_lab", vfx_lab_mod);
    const vfx_gpu_tests = b.addTest(.{ .root_module = vfx_gpu_test_mod });
    const vfx_gpu_test_step = b.step("test-vfx-lab-gpu", "Validate external compute-to-HDR instancing on a real GPU");
    if (target.result.os.tag == .windows) {
        const install_vfx_gpu_tests = b.addInstallArtifact(vfx_gpu_tests, .{ .dest_sub_path = "vfx-lab-gpu-tests.exe" });
        const run_vfx_gpu_tests = b.addSystemCommand(&.{"zig-out/bin/vfx-lab-gpu-tests.exe"});
        run_vfx_gpu_tests.setCwd(b.path("."));
        run_vfx_gpu_tests.step.dependOn(&install_vfx_gpu_tests.step);
        run_vfx_gpu_tests.step.dependOn(&wgpu_dll.step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            const install_sdl = b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll");
            run_vfx_gpu_tests.step.dependOn(&install_sdl.step);
        }
        vfx_gpu_test_step.dependOn(&run_vfx_gpu_tests.step);
    } else {
        vfx_gpu_test_step.dependOn(&b.addRunArtifact(vfx_gpu_tests).step);
    }
    gpu_test_step.dependOn(vfx_gpu_test_step);
    const gallery_gpu_test_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/effects-gallery/gpu_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gallery_gpu_test_mod.addImport("engine", engine_mod);
    gallery_gpu_test_mod.addImport("graphics", graphics_mod);
    gallery_gpu_test_mod.addImport("prism", prism_mod);
    gallery_gpu_test_mod.addImport("wgpu_gpu", wgpu_gpu_mod);
    gallery_gpu_test_mod.addImport("gpu_3d", gpu_3d_mod);
    gallery_gpu_test_mod.addImport("render_3d", render_3d_mod);
    gallery_gpu_test_mod.addImport("effects_gallery", effects_gallery_mod);
    const gallery_gpu_tests = b.addTest(.{ .root_module = gallery_gpu_test_mod });
    const gallery_gpu_test_step = b.step("test-effects-gallery-gpu", "Validate the public-API effect gallery pixels on a real GPU");
    if (target.result.os.tag == .windows) {
        const install_gallery_gpu_tests = b.addInstallArtifact(gallery_gpu_tests, .{ .dest_sub_path = "effects-gallery-gpu-tests.exe" });
        const run_gallery_gpu_tests = b.addSystemCommand(&.{"zig-out/bin/effects-gallery-gpu-tests.exe"});
        run_gallery_gpu_tests.setCwd(b.path("."));
        run_gallery_gpu_tests.step.dependOn(&install_gallery_gpu_tests.step);
        run_gallery_gpu_tests.step.dependOn(&wgpu_dll.step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            const install_sdl = b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll");
            run_gallery_gpu_tests.step.dependOn(&install_sdl.step);
        }
        gallery_gpu_test_step.dependOn(&run_gallery_gpu_tests.step);
    } else {
        gallery_gpu_test_step.dependOn(&b.addRunArtifact(gallery_gpu_tests).step);
    }
    gpu_test_step.dependOn(gallery_gpu_test_step);

    // Focused GPU checks. Filters are compile-time: the default test runner rejects `--test-filter`.
    const r16_gpu_tests = b.addTest(.{ .name = "r16-gpu-tests", .root_module = gpu_test_mod, .filters = &.{"R16:"} });
    const plan12_gpu_tests = b.addTest(.{ .name = "plan12-gpu-tests", .root_module = gpu_test_mod, .filters = &.{"plan 12:"} });
    const lit_features_gpu_tests = b.addTest(.{ .name = "lit-features-gpu-tests", .root_module = gpu_test_mod, .filters = &.{"0.6 lit:"} });
    const r16_gpu_step = b.step("test-r16-gpu", "R16: particle between two glasses in both camera directions");
    const plan12_gpu_step = b.step("test-plan12-gpu", "Plan 12: GPU visible set versus the CPU oracle");
    const lit_features_gpu_step = b.step("test-lit-features-gpu", "0.6 lit path: specular, height, decal, light maps, TEXCOORD_1, anisotropy, IOR");
    if (target.result.os.tag == .windows) {
        const install_r16_gpu_tests = b.addInstallArtifact(r16_gpu_tests, .{ .dest_sub_path = "r16-gpu-tests.exe" });
        const run_r16 = b.addSystemCommand(&.{"zig-out/bin/r16-gpu-tests.exe"});
        run_r16.setCwd(b.path("."));
        run_r16.step.dependOn(&install_r16_gpu_tests.step);
        run_r16.step.dependOn(&wgpu_dll.step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            const install_sdl = b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll");
            run_r16.step.dependOn(&install_sdl.step);
        }
        r16_gpu_step.dependOn(&run_r16.step);
        const install_plan12_gpu_tests = b.addInstallArtifact(plan12_gpu_tests, .{ .dest_sub_path = "plan12-gpu-tests.exe" });
        const run_plan12 = b.addSystemCommand(&.{"zig-out/bin/plan12-gpu-tests.exe"});
        run_plan12.setCwd(b.path("."));
        run_plan12.step.dependOn(&install_plan12_gpu_tests.step);
        run_plan12.step.dependOn(&wgpu_dll.step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            const install_sdl = b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll");
            run_plan12.step.dependOn(&install_sdl.step);
        }
        plan12_gpu_step.dependOn(&run_plan12.step);
        const install_lit_features_gpu_tests = b.addInstallArtifact(lit_features_gpu_tests, .{ .dest_sub_path = "lit-features-gpu-tests.exe" });
        const run_lit_features = b.addSystemCommand(&.{"zig-out/bin/lit-features-gpu-tests.exe"});
        run_lit_features.setCwd(b.path("."));
        run_lit_features.step.dependOn(&install_lit_features_gpu_tests.step);
        run_lit_features.step.dependOn(&wgpu_dll.step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            const install_sdl = b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll");
            run_lit_features.step.dependOn(&install_sdl.step);
        }
        lit_features_gpu_step.dependOn(&run_lit_features.step);
    } else {
        r16_gpu_step.dependOn(&b.addRunArtifact(r16_gpu_tests).step);
        plan12_gpu_step.dependOn(&b.addRunArtifact(plan12_gpu_tests).step);
        lit_features_gpu_step.dependOn(&b.addRunArtifact(lit_features_gpu_tests).step);
    }
    // Compile the full GPU integration test in the normal WGPU example build.
    // Hosted Windows runners may not have a working native GPU adapter, but
    // compiler/type errors in the test fixture must still fail CI.
    wgpu_examples_step.dependOn(&vfx_gpu_tests.step);
    wgpu_examples_step.dependOn(&gallery_gpu_tests.step);

    const visual_wgpu_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-wgpu/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_wgpu_mod.addImport("engine", engine_mod);
    visual_wgpu_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_wgpu_mod.addImport("graphics", graphics_mod);
    visual_wgpu_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_wgpu_mod.addImport("draw_2d", draw_2d_mod);
    const visual_wgpu_exe = b.addExecutable(.{ .name = "visual-wgpu", .root_module = visual_wgpu_mod });
    const install_wgpu = b.addInstallArtifact(visual_wgpu_exe, .{});
    const build_wgpu_step = b.step("build-visual-wgpu", "Build the native wgpu migration demo");
    build_wgpu_step.dependOn(&install_wgpu.step);
    const run_wgpu_step = b.step("run-visual-wgpu", "Run the native wgpu migration demo");
    if (target.result.os.tag == .windows) {
        // Same loader constraint as the GPU tests: run the installed copy with its DLLs beside it.
        const run_wgpu = b.addSystemCommand(&.{"zig-out/bin/visual-wgpu.exe"});
        run_wgpu.setCwd(b.path("."));
        run_wgpu.step.dependOn(&install_wgpu.step);
        run_wgpu.step.dependOn(&wgpu_dll.step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            const install_sdl = b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll");
            run_wgpu.step.dependOn(&install_sdl.step);
        }
        run_wgpu_step.dependOn(&run_wgpu.step);
    } else {
        run_wgpu_step.dependOn(&b.addRunArtifact(visual_wgpu_exe).step);
    }

    // Visual GPU hello (D2): SDL3 window + SDL_GPU triangle & rect. Run with `zig build run-visual-gpu`.
    const visual_gpu_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-gpu/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_gpu_mod.addImport("engine", engine_mod);
    visual_gpu_mod.addImport("window", window_mod);
    visual_gpu_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_gpu_mod.addImport("graphics", graphics_mod);
    visual_gpu_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_gpu_mod.addImport("draw_2d", draw_2d_mod);

    const visual_gpu_exe = b.addExecutable(.{
        .name = "visual-gpu",
        .root_module = visual_gpu_mod,
    });
    if (wgpu_missing) |fail| visual_gpu_exe.step.dependOn(&fail.step) else b.installArtifact(visual_gpu_exe);

    const run_visual_gpu = addVisualRun(b, target, visual_gpu_exe, wgpu_missing);
    const run_visual_gpu_step = b.step("run-visual-gpu", "Open the native SDL3 + SDL_GPU hello window (D2)");
    run_visual_gpu_step.dependOn(&run_visual_gpu.step);

    // Visual 2D hello (D3): Camera2D, Sprite, Transform2D, and batched textures. Run with `zig build run-visual-2d`.
    const visual_2d_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-2d/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_2d_mod.addImport("engine", engine_mod);
    visual_2d_mod.addImport("zengy", mods.zengy_mod);
    visual_2d_mod.addImport("window", window_mod);
    visual_2d_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_2d_mod.addImport("graphics", graphics_mod);
    visual_2d_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_2d_mod.addImport("draw_2d", draw_2d_mod);
    visual_2d_mod.addImport("scene", scene_mod);
    visual_2d_mod.addImport("camera", camera_mod);
    visual_2d_mod.addImport("render_2d", render_2d_mod);

    const visual_2d_exe = b.addExecutable(.{
        .name = "visual-2d",
        .root_module = visual_2d_mod,
    });
    if (wgpu_missing) |fail| visual_2d_exe.step.dependOn(&fail.step) else b.installArtifact(visual_2d_exe);

    const run_visual_2d = addVisualRun(b, target, visual_2d_exe, wgpu_missing);
    const run_visual_2d_step = b.step("run-visual-2d", "Open the native SDL3 2D sprites & Camera2D demo (D3)");
    run_visual_2d_step.dependOn(&run_visual_2d.step);

    // Visual Plume Widget Gallery: full ui-widgets + ui-plume showcase. Run with `zig build run-visual-plume`.
    const visual_plume_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-plume/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_plume_mod.addImport("engine", engine_mod);
    visual_plume_mod.addImport("zengy", mods.zengy_mod);
    visual_plume_mod.addImport("window", window_mod);
    visual_plume_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_plume_mod.addImport("graphics", graphics_mod);
    visual_plume_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_plume_mod.addImport("draw_2d", draw_2d_mod);
    visual_plume_mod.addImport("ui_core", ui_core_mod);
    visual_plume_mod.addImport("ui_widgets", ui_widgets_mod);
    visual_plume_mod.addImport("ui_plume", ui_plume_mod);

    const visual_plume_exe = b.addExecutable(.{
        .name = "visual-plume",
        .root_module = visual_plume_mod,
    });
    if (wgpu_missing) |fail| visual_plume_exe.step.dependOn(&fail.step) else b.installArtifact(visual_plume_exe);

    const run_visual_plume = addVisualRun(b, target, visual_plume_exe, wgpu_missing);
    const run_visual_plume_step = b.step("run-visual-plume", "Open the native SDL3 Plume Widget Gallery demo");
    run_visual_plume_step.dependOn(&run_visual_plume.step);

    // Plume editor shell: docking and the editor widget set. Run with `zig build run-visual-plume-editor`.
    const visual_plume_editor_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-plume-editor/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_plume_editor_mod.addImport("engine", engine_mod);
    visual_plume_editor_mod.addImport("zengy", mods.zengy_mod);
    visual_plume_editor_mod.addImport("window", window_mod);
    visual_plume_editor_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_plume_editor_mod.addImport("graphics", graphics_mod);
    visual_plume_editor_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_plume_editor_mod.addImport("draw_2d", draw_2d_mod);
    visual_plume_editor_mod.addImport("ui_core", ui_core_mod);
    visual_plume_editor_mod.addImport("ui_widgets", ui_widgets_mod);
    visual_plume_editor_mod.addImport("ui_plume", ui_plume_mod);

    const visual_plume_editor_exe = b.addExecutable(.{
        .name = "visual-plume-editor",
        .root_module = visual_plume_editor_mod,
    });
    if (wgpu_missing) |fail| visual_plume_editor_exe.step.dependOn(&fail.step) else b.installArtifact(visual_plume_editor_exe);

    const run_visual_plume_editor = addVisualRun(b, target, visual_plume_editor_exe, wgpu_missing);
    const run_visual_plume_editor_step = b.step("run-visual-plume-editor", "Open the Plume editor widgets demo");
    run_visual_plume_editor_step.dependOn(&run_visual_plume_editor.step);

    if (integrations) |ext| {
        // Visual UI hello (D4): UiTree, ui_markup, font atlas text, click, textbox & clipping. Run with `zig build run-visual-ui`.
        const visual_ui_mod = b.createModule(.{
            .root_source_file = b.path("examples/visual-ui/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        visual_ui_mod.addImport("engine", engine_mod);
        visual_ui_mod.addImport("zengy", mods.zengy_mod);
        visual_ui_mod.addImport("window", window_mod);
        visual_ui_mod.addImport("window_sdl3", window_sdl3_mod);
        visual_ui_mod.addImport("graphics", graphics_mod);
        visual_ui_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
        visual_ui_mod.addImport("draw_2d", draw_2d_mod);
        visual_ui_mod.addImport("ui_core", ui_core_mod);
        visual_ui_mod.addImport("ui_markup", ext.ui_markup_mod);

        const visual_ui_exe = b.addExecutable(.{
            .name = "visual-ui",
            .root_module = visual_ui_mod,
        });
        if (wgpu_missing) |fail| visual_ui_exe.step.dependOn(&fail.step) else b.installArtifact(visual_ui_exe);
        wgpu_examples_step.dependOn(&b.addInstallArtifact(visual_ui_exe, .{}).step);

        const run_visual_ui = addVisualRun(b, target, visual_ui_exe, wgpu_missing);
        const run_visual_ui_step = b.step("run-visual-ui", "Open the native SDL3 UI & text demo (D4)");
        run_visual_ui_step.dependOn(&run_visual_ui.step);

        // Visual Playground (D5): integrated 2D scene + UI panel (FPS, Spawn, Log). Run with `zig build run-visual-playground`.
        const visual_pg_mod = b.createModule(.{
            .root_source_file = b.path("examples/visual-playground/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        visual_pg_mod.addImport("engine", engine_mod);
        visual_pg_mod.addImport("zengy", mods.zengy_mod);
        visual_pg_mod.addImport("window", window_mod);
        visual_pg_mod.addImport("window_sdl3", window_sdl3_mod);
        visual_pg_mod.addImport("graphics", graphics_mod);
        visual_pg_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
        visual_pg_mod.addImport("draw_2d", draw_2d_mod);
        visual_pg_mod.addImport("scene", scene_mod);
        visual_pg_mod.addImport("camera", camera_mod);
        visual_pg_mod.addImport("render_2d", render_2d_mod);
        visual_pg_mod.addImport("ui_core", ui_core_mod);
        visual_pg_mod.addImport("ui_markup", ext.ui_markup_mod);

        const visual_pg_exe = b.addExecutable(.{
            .name = "visual-playground",
            .root_module = visual_pg_mod,
        });
        if (wgpu_missing) |fail| visual_pg_exe.step.dependOn(&fail.step) else b.installArtifact(visual_pg_exe);
        wgpu_examples_step.dependOn(&b.addInstallArtifact(visual_pg_exe, .{}).step);

        const run_visual_pg = addVisualRun(b, target, visual_pg_exe, wgpu_missing);
        const run_visual_pg_step = b.step("run-visual-playground", "Open the integrated 2D + UI Visual Playground (D5)");
        run_visual_pg_step.dependOn(&run_visual_pg.step);

        // Plugin tools example: plugin-owned runtime controls and deterministic ECS item spawning.
        const plugin_tools_mod = b.createModule(.{
            .root_source_file = b.path("examples/plugins/runtime-ui/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        plugin_tools_mod.addImport("engine", engine_mod);
        plugin_tools_mod.addImport("zengy", mods.zengy_mod);
        plugin_tools_mod.addImport("window", window_mod);
        plugin_tools_mod.addImport("window_sdl3", window_sdl3_mod);
        plugin_tools_mod.addImport("graphics", graphics_mod);
        plugin_tools_mod.addImport("ui_core", ui_core_mod);
        plugin_tools_mod.addImport("ui_markup", ext.ui_markup_mod);
        const plugin_tools_plugin_mod = b.createModule(.{
            .root_source_file = b.path("examples/plugins/runtime-ui/plugin.zig"),
            .target = target,
            .optimize = optimize,
        });
        plugin_tools_plugin_mod.addImport("engine", engine_mod);
        plugin_tools_plugin_mod.addImport("ui_core", ui_core_mod);
        plugin_tools_plugin_mod.addImport("ui_markup", ext.ui_markup_mod);
        plugin_tools_mod.addImport("plugin", plugin_tools_plugin_mod);

        const plugin_tools_exe = b.addExecutable(.{
            .name = "plugin-tools",
            .root_module = plugin_tools_mod,
        });
        if (wgpu_missing) |fail| plugin_tools_exe.step.dependOn(&fail.step) else b.installArtifact(plugin_tools_exe);
        const run_plugin_tools = addVisualRun(b, target, plugin_tools_exe, wgpu_missing);
        const run_plugin_tools_step = b.step("run-plugin-tools", "Open the plugin-owned runtime tools example");
        run_plugin_tools_step.dependOn(&run_plugin_tools.step);

        const plugin_tools_tests = b.addTest(.{ .root_module = plugin_tools_plugin_mod });
        const run_plugin_tools_tests = b.addRunArtifact(plugin_tools_tests);
        const test_plugin_tools_step = b.step("test-plugin-tools", "Run headless plugin-tools behavior tests");
        test_plugin_tools_step.dependOn(&run_plugin_tools_tests.step);
    }

    if (integrations) |ext| {
        // Visual Python (PocketPy + SDL_GPU): Python script driving `engine.draw_rect`. Run with `zig build run-visual-python`.
        const visual_py_mod = b.createModule(.{
            .root_source_file = b.path("examples/visual-python/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        visual_py_mod.addImport("engine", engine_mod);
        visual_py_mod.addImport("window_sdl3", window_sdl3_mod);
        visual_py_mod.addImport("graphics", graphics_mod);
        visual_py_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
        visual_py_mod.addImport("draw_2d", draw_2d_mod);
        visual_py_mod.addImport("scripting_host", scripting_host_mod);
        visual_py_mod.addImport("scripting_python", ext.scripting_python_mod);

        const visual_py_exe = b.addExecutable(.{
            .name = "visual-python",
            .root_module = visual_py_mod,
        });
        if (wgpu_missing) |fail| visual_py_exe.step.dependOn(&fail.step) else b.installArtifact(visual_py_exe);
        wgpu_examples_step.dependOn(&b.addInstallArtifact(visual_py_exe, .{}).step);

        const run_visual_py = addVisualRun(b, target, visual_py_exe, wgpu_missing);
        const run_visual_py_step = b.step("run-visual-python", "Open the PocketPy + SDL_GPU visual demo");
        run_visual_py_step.dependOn(&run_visual_py.step);
    }

    // Visual 3D (Phase E): 3D unlit meshes, depth buffer, Camera3D & frustum culling. Run with `zig build run-visual-3d`.
    const visual_3d_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-3d/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_3d_mod.addImport("zengy", mods.zengy_mod);
    visual_3d_mod.addImport("engine", engine_mod);
    visual_3d_mod.addImport("window", window_mod);
    visual_3d_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_3d_mod.addImport("graphics", graphics_mod);
    visual_3d_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_3d_mod.addImport("camera", camera_mod);
    visual_3d_mod.addImport("render_3d", render_3d_mod);

    const visual_3d_exe = b.addExecutable(.{
        .name = "visual-3d",
        .root_module = visual_3d_mod,
    });
    if (wgpu_missing) |fail| visual_3d_exe.step.dependOn(&fail.step) else b.installArtifact(visual_3d_exe);

    const run_visual_3d = addVisualRun(b, target, visual_3d_exe, wgpu_missing);
    const run_visual_3d_step = b.step("run-visual-3d", "Open the Phase E 3D Foundation demo");
    run_visual_3d_step.dependOn(&run_visual_3d.step);

    // Visual glTF 2.0 / GLB Loader & Runtime Bridge demo. Run with `zig build run-visual-gltf -Dzengy-profile=desktop`.
    const visual_gltf_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-gltf/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_gltf_mod.addImport("zengy", mods.zengy_mod);
    visual_gltf_mod.addImport("engine", engine_mod);
    visual_gltf_mod.addImport("assets", assets_mod);
    visual_gltf_mod.addImport("window", window_mod);
    visual_gltf_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_gltf_mod.addImport("graphics", graphics_mod);
    visual_gltf_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_gltf_mod.addImport("camera", camera_mod);
    visual_gltf_mod.addImport("render_3d", render_3d_mod);

    const visual_gltf_exe = b.addExecutable(.{
        .name = "visual-gltf",
        .root_module = visual_gltf_mod,
    });
    if (wgpu_missing) |fail| visual_gltf_exe.step.dependOn(&fail.step) else b.installArtifact(visual_gltf_exe);

    const run_visual_gltf = addVisualRun(b, target, visual_gltf_exe, wgpu_missing);
    if (b.option([]const u8, "visual-gltf-path", "Optional GLB path for run-visual-gltf")) |glb_path| {
        run_visual_gltf.addArgs(&.{ "--glb", glb_path });
    }
    const run_visual_gltf_step = b.step("run-visual-gltf", "Open the Visual glTF 2.0 / GLB Runtime Bridge demo");
    run_visual_gltf_step.dependOn(&run_visual_gltf.step);

    // Visual Animation & Character Controller demo. Run with `zig build run-visual-animation -Dzengy-profile=desktop`.
    const visual_animation_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-animation/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_animation_mod.addImport("zengy", mods.zengy_mod);
    visual_animation_mod.addImport("engine", engine_mod);
    visual_animation_mod.addImport("assets", assets_mod);
    visual_animation_mod.addImport("window", window_mod);
    visual_animation_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_animation_mod.addImport("graphics", graphics_mod);
    visual_animation_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_animation_mod.addImport("camera", camera_mod);
    visual_animation_mod.addImport("render_3d", render_3d_mod);
    visual_animation_mod.addImport("scene", mods.scene_mod);
    visual_animation_mod.addImport("animation", mods.animation_mod);

    const visual_animation_exe = b.addExecutable(.{
        .name = "visual-animation",
        .root_module = visual_animation_mod,
    });
    if (wgpu_missing) |fail| visual_animation_exe.step.dependOn(&fail.step) else b.installArtifact(visual_animation_exe);

    const run_visual_animation = addVisualRun(b, target, visual_animation_exe, wgpu_missing);
    if (b.option([]const u8, "visual-animation-path", "Optional GLB path for run-visual-animation")) |glb_path| {
        run_visual_animation.addArgs(&.{ "--glb", glb_path });
    }
    const run_visual_animation_step = b.step("run-visual-animation", "Open the Visual Animation & Character Controller demo");
    run_visual_animation_step.dependOn(&run_visual_animation.step);

    if (integrations) |ext| {
        // Visual Character Controller + Animation State Machine demo. Run with `zig build run-visual-character-animation -Dzengy-profile=desktop`.
        const visual_char_anim_mod = b.createModule(.{
            .root_source_file = b.path("examples/visual-character-animation/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        visual_char_anim_mod.addImport("zengy", mods.zengy_mod);
        visual_char_anim_mod.addImport("engine", engine_mod);
        visual_char_anim_mod.addImport("assets", assets_mod);
        visual_char_anim_mod.addImport("window", window_mod);
        visual_char_anim_mod.addImport("window_sdl3", window_sdl3_mod);
        visual_char_anim_mod.addImport("graphics", graphics_mod);
        visual_char_anim_mod.addImport("gpu_3d", gpu_3d_mod);
        visual_char_anim_mod.addImport("camera", camera_mod);
        visual_char_anim_mod.addImport("render_3d", render_3d_mod);
        visual_char_anim_mod.addImport("scene", mods.scene_mod);
        visual_char_anim_mod.addImport("animation", mods.animation_mod);
        visual_char_anim_mod.addImport("character", ext.character_mod);

        const visual_char_anim_exe = b.addExecutable(.{
            .name = "visual-character-animation",
            .root_module = visual_char_anim_mod,
        });
        if (wgpu_missing) |fail| visual_char_anim_exe.step.dependOn(&fail.step) else b.installArtifact(visual_char_anim_exe);
        wgpu_examples_step.dependOn(&b.addInstallArtifact(visual_char_anim_exe, .{}).step);

        const run_visual_char_anim = addVisualRun(b, target, visual_char_anim_exe, wgpu_missing);
        const run_visual_char_anim_step = b.step("run-visual-character-animation", "Open the Visual Character Controller & Animation State Machine demo");
        run_visual_char_anim_step.dependOn(&run_visual_char_anim.step);
    }

    // Visual Custom & Extended Material demo. Run with `zig build run-visual-custom-material -Dzengy-profile=desktop`.
    const visual_custom_mat_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-custom-material/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_custom_mat_mod.addImport("zengy", mods.zengy_mod);
    visual_custom_mat_mod.addImport("gpu_3d", gpu_3d_mod);
    const visual_custom_mat_exe = b.addExecutable(.{
        .name = "visual-custom-material",
        .root_module = visual_custom_mat_mod,
    });
    if (wgpu_missing) |fail| visual_custom_mat_exe.step.dependOn(&fail.step) else b.installArtifact(visual_custom_mat_exe);
    const run_visual_custom_mat = addVisualRun(b, target, visual_custom_mat_exe, wgpu_missing);
    const run_visual_custom_mat_step = b.step("run-visual-custom-material", "Open the Visual Custom & Extended WESL Material demo");
    run_visual_custom_mat_step.dependOn(&run_visual_custom_mat.step);

    // Visual render extension consumer of generated material bindings. Run with `zig build run-visual-render-extension -Dzengy-profile=desktop`.
    const visual_render_extension_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-render-extension/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_render_extension_mod.addImport("zengy", mods.zengy_mod);
    visual_render_extension_mod.addImport("gpu_3d", gpu_3d_mod);
    const visual_render_extension_exe = b.addExecutable(.{
        .name = "visual-render-extension",
        .root_module = visual_render_extension_mod,
    });
    if (wgpu_missing) |fail| visual_render_extension_exe.step.dependOn(&fail.step) else b.installArtifact(visual_render_extension_exe);
    const build_visual_render_extension = b.step("build-visual-render-extension", "Build the reflected material binding showcase");
    build_visual_render_extension.dependOn(&visual_render_extension_exe.step);
    const run_visual_render_extension = addVisualRun(b, target, visual_render_extension_exe, wgpu_missing);
    const run_visual_render_extension_step = b.step("run-visual-render-extension", "Open the reflected material binding showcase");
    run_visual_render_extension_step.dependOn(&run_visual_render_extension.step);

    // Visual 3D Physics Showcase. Run with `zig build run-visual-physics -Dzengy-profile=desktop`.
    const visual_physics_mod = b.createModule(.{
        .root_source_file = b.path("examples/physics/visual.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_physics_mod.addImport("zengy", mods.zengy_mod);
    visual_physics_mod.addImport("engine", engine_mod);
    visual_physics_mod.addImport("scene", scene_mod);
    visual_physics_mod.addImport("physics", physics_mod);
    visual_physics_mod.addImport("window", window_mod);
    visual_physics_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_physics_mod.addImport("graphics", graphics_mod);
    visual_physics_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_physics_mod.addImport("draw_2d", draw_2d_mod);
    visual_physics_mod.addImport("input", input_mod);
    visual_physics_mod.addImport("input_sdl3", input_sdl3_mod);
    visual_physics_mod.addImport("camera", camera_mod);
    visual_physics_mod.addImport("render_3d", render_3d_mod);
    visual_physics_mod.addImport("gizmos", gizmos_mod);
    visual_physics_mod.addImport("ui_core", ui_core_mod);
    visual_physics_mod.addImport("ui_widgets", ui_widgets_mod);
    visual_physics_mod.addImport("ui_plume", ui_plume_mod);

    const visual_physics_exe = b.addExecutable(.{
        .name = "visual-physics",
        .root_module = visual_physics_mod,
    });
    if (wgpu_missing) |fail| visual_physics_exe.step.dependOn(&fail.step) else b.installArtifact(visual_physics_exe);

    const run_visual_physics = addVisualRun(b, target, visual_physics_exe, wgpu_missing);
    const run_visual_physics_step = b.step("run-visual-physics", "Open the 3D Visual Physics Showcase");
    run_visual_physics_step.dependOn(&run_visual_physics.step);

    // Headless Camera & Projection example. Run with `zig build run-camera`.
    const camera_example_mod = b.createModule(.{
        .root_source_file = b.path("examples/camera/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    camera_example_mod.addImport("engine", engine_mod);
    camera_example_mod.addImport("camera", camera_mod);

    const camera_example_exe = b.addExecutable(.{
        .name = "camera-example",
        .root_module = camera_example_mod,
    });
    b.installArtifact(camera_example_exe);

    const run_camera = b.addRunArtifact(camera_example_exe);
    const run_camera_step = b.step("run-camera", "Run the headless Camera & Projection example");
    run_camera_step.dependOn(&run_camera.step);

    // Camera follow and farm interaction demo. Run with `zig build run-visual-camera`.
    const visual_camera_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-camera/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_camera_mod.addImport("engine", engine_mod);
    visual_camera_mod.addImport("zengy", mods.zengy_mod);
    visual_camera_mod.addImport("window", window_mod);
    visual_camera_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_camera_mod.addImport("graphics", graphics_mod);
    visual_camera_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_camera_mod.addImport("draw_2d", draw_2d_mod);
    visual_camera_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_camera_mod.addImport("input", input_mod);
    visual_camera_mod.addImport("camera", camera_mod);
    visual_camera_mod.addImport("render_3d", render_3d_mod);
    visual_camera_mod.addImport("scene", scene_mod);

    const visual_camera_exe = b.addExecutable(.{
        .name = "visual-camera",
        .root_module = visual_camera_mod,
    });
    if (wgpu_missing) |fail| visual_camera_exe.step.dependOn(&fail.step) else b.installArtifact(visual_camera_exe);

    const run_visual_camera = addVisualRun(b, target, visual_camera_exe, wgpu_missing);
    const run_visual_camera_step = b.step("run-visual-camera", "Open the camera and farm interaction demo");
    run_visual_camera_step.dependOn(&run_visual_camera.step);

    // Visual PS5 DualSense / Gamepad & Haptics demo. Run with `zig build run-visual-gamepad`.
    const visual_gamepad_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-gamepad/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_gamepad_mod.addImport("engine", engine_mod);
    visual_gamepad_mod.addImport("zengy", mods.zengy_mod);
    visual_gamepad_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_gamepad_mod.addImport("graphics", graphics_mod);
    visual_gamepad_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_gamepad_mod.addImport("draw_2d", draw_2d_mod);
    visual_gamepad_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_gamepad_mod.addImport("input", input_mod);
    visual_gamepad_mod.addImport("input_haptics", input_haptics_mod);
    visual_gamepad_mod.addImport("input_sdl3", input_sdl3_mod);
    visual_gamepad_mod.addImport("camera", camera_mod);
    visual_gamepad_mod.addImport("render_3d", render_3d_mod);

    const visual_gamepad_exe = b.addExecutable(.{
        .name = "visual-gamepad",
        .root_module = visual_gamepad_mod,
    });
    if (wgpu_missing) |fail| visual_gamepad_exe.step.dependOn(&fail.step) else b.installArtifact(visual_gamepad_exe);

    const run_visual_gamepad = addVisualRun(b, target, visual_gamepad_exe, wgpu_missing);
    const run_visual_gamepad_step = b.step("run-visual-gamepad", "Open the Visual PS5 DualSense & Haptics demo");
    run_visual_gamepad_step.dependOn(&run_visual_gamepad.step);

    // Visual Audio, State & Time demo. Run with `zig build run-visual-audio`.
    const visual_audio_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-audio/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_audio_mod.addImport("engine", engine_mod);
    visual_audio_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_audio_mod.addImport("graphics", graphics_mod);
    visual_audio_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_audio_mod.addImport("draw_2d", draw_2d_mod);
    visual_audio_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_audio_mod.addImport("input", input_mod);
    visual_audio_mod.addImport("input_sdl3", input_sdl3_mod);
    visual_audio_mod.addImport("camera", camera_mod);
    visual_audio_mod.addImport("render_3d", render_3d_mod);
    visual_audio_mod.addImport("state", state_mod);
    visual_audio_mod.addImport("audio", audio_mod);
    visual_audio_mod.addImport("audio_zaudio", audio_zaudio_mod);

    const visual_audio_exe = b.addExecutable(.{
        .name = "visual-audio",
        .root_module = visual_audio_mod,
    });
    if (wgpu_missing) |fail| visual_audio_exe.step.dependOn(&fail.step) else b.installArtifact(visual_audio_exe);

    const run_visual_audio = addVisualRun(b, target, visual_audio_exe, wgpu_missing);
    const run_visual_audio_step = b.step("run-visual-audio", "Open the Visual Audio, State & Time demo");
    run_visual_audio_step.dependOn(&run_visual_audio.step);

    // Visual PBR, Shadows, Sky, AutoExposure & Tonemapping demo. Run with `zig build run-visual-pbr`.
    const visual_pbr_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-pbr/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_pbr_mod.addImport("engine", engine_mod);
    visual_pbr_mod.addImport("zengy", mods.zengy_mod);
    visual_pbr_mod.addImport("window", window_mod);
    visual_pbr_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_pbr_mod.addImport("graphics", graphics_mod);
    visual_pbr_mod.addImport("testing_sdk", testing_sdk_mod);
    visual_pbr_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_pbr_mod.addImport("draw_2d", draw_2d_mod);
    visual_pbr_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_pbr_mod.addImport("input", input_mod);
    visual_pbr_mod.addImport("input_sdl3", input_sdl3_mod);
    visual_pbr_mod.addImport("camera", camera_mod);
    visual_pbr_mod.addImport("render_3d", render_3d_mod);
    visual_pbr_mod.addImport("gizmos", gizmos_mod);
    visual_pbr_mod.addImport("ui_core", ui_core_mod);
    visual_pbr_mod.addImport("ui_widgets", ui_widgets_mod);
    visual_pbr_mod.addImport("ui_plume", ui_plume_mod);

    const visual_pbr_exe = b.addExecutable(.{
        .name = "visual-pbr",
        .root_module = visual_pbr_mod,
    });
    if (wgpu_missing) |fail| visual_pbr_exe.step.dependOn(&fail.step) else b.installArtifact(visual_pbr_exe);

    const run_visual_pbr = addVisualRun(b, target, visual_pbr_exe, wgpu_missing);
    const run_visual_pbr_step = b.step("run-visual-pbr", "Open the Visual PBR, Shadows, AutoExposure & Tonemapping demo");
    run_visual_pbr_step.dependOn(&run_visual_pbr.step);

    // Procedural city rendering workload with static infrastructure and moving traffic.
    const visual_city_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-city/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_city_mod.addImport("engine", engine_mod);
    visual_city_mod.addImport("zengy", mods.zengy_mod);
    visual_city_mod.addImport("window", window_mod);
    visual_city_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_city_mod.addImport("graphics", graphics_mod);
    visual_city_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_city_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_city_mod.addImport("input", input_mod);
    visual_city_mod.addImport("camera", camera_mod);
    visual_city_mod.addImport("render_3d", render_3d_mod);
    visual_city_mod.addImport("draw_2d", draw_2d_mod);
    visual_city_mod.addImport("ui_core", ui_core_mod);
    visual_city_mod.addImport("ui_widgets", ui_widgets_mod);
    visual_city_mod.addImport("ui_plume", ui_plume_mod);

    const visual_city_exe = b.addExecutable(.{
        .name = "visual-city",
        .root_module = visual_city_mod,
    });
    if (wgpu_missing) |fail| visual_city_exe.step.dependOn(&fail.step) else b.installArtifact(visual_city_exe);

    const run_visual_city = addVisualRun(b, target, visual_city_exe, wgpu_missing);
    const run_visual_city_step = b.step("run-visual-city", "Open the procedural city rendering workload");
    run_visual_city_step.dependOn(&run_visual_city.step);

    const run_renderer_scale = b.addRunArtifact(visual_city_exe);
    run_renderer_scale.addArg("--renderer-scale");
    if (wgpu_missing) |fail| run_renderer_scale.step.dependOn(&fail.step);
    const run_renderer_scale_step = b.step("run-renderer-scale", "Run the fixed 1,024-object renderer scalability workload");
    run_renderer_scale_step.dependOn(&run_renderer_scale.step);

    // Visual 3D Gizmos Showcase. Run with `zig build run-visual-gizmos`.
    const visual_gizmos_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-gizmos/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_gizmos_mod.addImport("engine", engine_mod);
    visual_gizmos_mod.addImport("zengy", mods.zengy_mod);
    visual_gizmos_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_gizmos_mod.addImport("graphics", graphics_mod);
    visual_gizmos_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_gizmos_mod.addImport("draw_2d", draw_2d_mod);
    visual_gizmos_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_gizmos_mod.addImport("input", input_mod);
    visual_gizmos_mod.addImport("input_sdl3", input_sdl3_mod);
    visual_gizmos_mod.addImport("camera", camera_mod);
    visual_gizmos_mod.addImport("render_3d", render_3d_mod);
    visual_gizmos_mod.addImport("gizmos", gizmos_mod);

    const visual_gizmos_exe = b.addExecutable(.{
        .name = "visual-gizmos",
        .root_module = visual_gizmos_mod,
    });
    if (wgpu_missing) |fail| visual_gizmos_exe.step.dependOn(&fail.step) else b.installArtifact(visual_gizmos_exe);

    const run_visual_gizmos = addVisualRun(b, target, visual_gizmos_exe, wgpu_missing);
    const run_visual_gizmos_step = b.step("run-visual-gizmos", "Open the Visual 3D Gizmos Showcase");
    run_visual_gizmos_step.dependOn(&run_visual_gizmos.step);

    // Visual Prism Stage 01+02 Showcase. Run with `zig build run-visual-prism`.
    const visual_prism_mod = b.createModule(.{
        .root_source_file = b.path("examples/visual-prism/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    visual_prism_mod.addImport("engine", engine_mod);
    visual_prism_mod.addImport("zengy", mods.zengy_mod);
    visual_prism_mod.addImport("window_sdl3", window_sdl3_mod);
    visual_prism_mod.addImport("graphics", graphics_mod);
    visual_prism_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    visual_prism_mod.addImport("draw_2d", draw_2d_mod);
    visual_prism_mod.addImport("gpu_3d", gpu_3d_mod);
    visual_prism_mod.addImport("testing_sdk", testing_sdk_mod);
    visual_prism_mod.addAnonymousImport("sky_hdr", .{
        .root_source_file = b.path("examples/visual-pbr/assets/sky.hdr"),
    });
    visual_prism_mod.addImport("input", input_mod);
    visual_prism_mod.addImport("input_sdl3", input_sdl3_mod);
    visual_prism_mod.addImport("camera", camera_mod);
    visual_prism_mod.addImport("render_3d", render_3d_mod);
    visual_prism_mod.addImport("gizmos", gizmos_mod);
    visual_prism_mod.addImport("shapes", shapes_mod);
    visual_prism_mod.addImport("dev_tools", dev_tools_mod);
    visual_prism_mod.addImport("prism", prism_mod);
    visual_prism_mod.addImport("fog_of_war", fog_of_war_mod);
    visual_prism_mod.addImport("vfx_lab", vfx_lab_mod);
    visual_prism_mod.addImport("effects_gallery", effects_gallery_mod);
    visual_prism_mod.addImport("helios", helios_mod);

    const visual_prism_exe = b.addExecutable(.{
        .name = "visual-prism",
        .root_module = visual_prism_mod,
    });
    if (wgpu_missing) |fail| visual_prism_exe.step.dependOn(&fail.step) else b.installArtifact(visual_prism_exe);

    const run_visual_prism = addVisualRun(b, target, visual_prism_exe, wgpu_missing);
    const run_visual_prism_step = b.step("run-visual-prism", "Open the Visual Prism Stage 01+02 Showcase");
    run_visual_prism_step.dependOn(&run_visual_prism.step);

    // Same existing world, optional GPU VFX plugin enabled for physical GPU visual review.
    const run_visual_vfx = addVisualRun(b, target, visual_prism_exe, wgpu_missing);
    run_visual_vfx.setEnvironmentVariable("ZENGY_VISUAL_VFX", "1");
    const run_visual_vfx_step = b.step("run-visual-vfx", "View the GPU compute and instanced HDR energy trail plugin");
    run_visual_vfx_step.dependOn(&run_visual_vfx.step);

    const run_visual_gallery = addVisualRun(b, target, visual_prism_exe, wgpu_missing);
    run_visual_gallery.setEnvironmentVariable("ZENGY_VISUAL_GALLERY", "1");
    const run_visual_gallery_step = b.step("run-visual-gallery", "View the ribbon, emitter, beam and shockwave example plugins");
    run_visual_gallery_step.dependOn(&run_visual_gallery.step);

    // Builds and installs only the examples already running on wgpu (plus runtime DLLs), without the SDL GPU ones.
    for ([_]*std.Build.Step.Compile{ visual_gpu_exe, visual_2d_exe, visual_plume_exe, visual_plume_editor_exe, visual_3d_exe, visual_camera_exe, visual_gamepad_exe, visual_audio_exe, visual_gizmos_exe, visual_pbr_exe, visual_city_exe, visual_prism_exe, visual_custom_mat_exe }) |exe| {
        wgpu_examples_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
    if (wgpu_present and target.result.os.tag == .windows) {
        wgpu_examples_step.dependOn(&b.addInstallBinFile(.{ .cwd_relative = b.pathJoin(&.{ wgpu_root, "lib", "wgpu_native.dll" }) }, "wgpu_native.dll").step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3_win64| {
            wgpu_examples_step.dependOn(&b.addInstallBinFile(sdl3_win64.path("SDL3.dll"), "SDL3.dll").step);
        }
    }

    // Render regression harness: renders the fixed scenarios of `visual-pbr` and compares them with
    // `tests/golden/visual-pbr` (`capture-check`) or rewrites those goldens (`capture-update`).
    // Needs a GPU and a window; see docs/roadmap/visual-risk-plan.md.
    const capture_check = addVisualRun(b, target, visual_pbr_exe, wgpu_missing);
    capture_check.setEnvironmentVariable("ZENGY_CAPTURE_DIR", "zig-out/capture");
    const capture_check_step = b.step("capture-check", "Render the visual-pbr scenarios and compare them with the golden images");
    capture_check_step.dependOn(&capture_check.step);

    const capture_update = addVisualRun(b, target, visual_pbr_exe, wgpu_missing);
    capture_update.setEnvironmentVariable("ZENGY_CAPTURE_DIR", "zig-out/capture");
    capture_update.setEnvironmentVariable("ZENGY_CAPTURE_UPDATE", "1");
    const capture_update_step = b.step("capture-update", "Re-render the visual-pbr scenarios and overwrite the golden images");
    capture_update_step.dependOn(&capture_update.step);

    const ui_examples_test: ?*std.Build.Step = if (integrations) |ext| blk: {
        const ui_examples_mod = b.createModule(.{
            .root_source_file = b.path("examples/ui/runner.zig"),
            .target = target,
            .optimize = optimize,
        });
        ui_examples_mod.addImport("engine", engine_mod);
        ui_examples_mod.addImport("graphics", graphics_mod);
        ui_examples_mod.addImport("ui_core", ui_core_mod);
        ui_examples_mod.addImport("ui_widgets", ui_widgets_mod);
        ui_examples_mod.addImport("ui_plume", ui_plume_mod);
        ui_examples_mod.addImport("ui_markup", ext.ui_markup_mod);

        const ui_examples_exe = b.addExecutable(.{
            .name = "ui-examples",
            .root_module = ui_examples_mod,
        });
        b.installArtifact(ui_examples_exe);

        const run_ui_examples_all = b.addRunArtifact(ui_examples_exe);
        run_ui_examples_all.addArg("--all");
        b.step("run-ui-examples", "Run all 54 headless UI examples").dependOn(&run_ui_examples_all.step);

        const run_ui_example_single = b.addRunArtifact(ui_examples_exe);
        if (b.option([]const u8, "example", "UI example name or 1-based index for run-ui-example")) |ex| {
            run_ui_example_single.addArg(ex);
        } else {
            run_ui_example_single.addArg("--all");
        }
        b.step("run-ui-example", "Run a single UI example (-Dexample=<name|index>) or --all").dependOn(&run_ui_example_single.step);

        const ui_examples_test_mod = b.createModule(.{
            .root_source_file = b.path("examples/ui/runner.zig"),
            .target = target,
            .optimize = optimize,
        });
        ui_examples_test_mod.addImport("engine", engine_mod);
        ui_examples_test_mod.addImport("graphics", graphics_mod);
        ui_examples_test_mod.addImport("ui_core", ui_core_mod);
        ui_examples_test_mod.addImport("ui_widgets", ui_widgets_mod);
        ui_examples_test_mod.addImport("ui_plume", ui_plume_mod);
        ui_examples_test_mod.addImport("ui_markup", ext.ui_markup_mod);
        const ui_examples_tests = b.addTest(.{ .root_module = ui_examples_test_mod });
        const run_ui_examples_tests = b.addRunArtifact(ui_examples_tests);
        const ui_examples_test_step = b.step("test-ui-examples", "Test all 54 headless UI examples");
        ui_examples_test_step.dependOn(&run_ui_examples_tests.step);
        break :blk &run_ui_examples_tests.step;
    } else null;

    return .{
        .install_c_plugin = install_c_plugin,
        .install_c_physics_plugins = install_c_physics_plugins,
        .capture_check_step = capture_check_step,
        .plugin_example_test_steps = .{ advanced_navigation_tests, occlusion_fade_tests, procedural_world_tests },
        .ui_examples_test_step = ui_examples_test,
        .village_smoke_step = village_smoke_step,
    };
}

fn addHeadlessPluginExample(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    engine_mod: *std.Build.Module,
    comptime slug: []const u8,
    comptime source: []const u8,
    comptime run_step_name: []const u8,
    comptime test_step_name: []const u8,
) *std.Build.Step {
    const app_mod = b.createModule(.{ .root_source_file = b.path(source), .target = target, .optimize = optimize });
    app_mod.addImport("engine", engine_mod);
    const exe = b.addExecutable(.{ .name = slug, .root_module = app_mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    b.step(run_step_name, b.fmt("Run the headless {s} plugin example", .{slug})).dependOn(&run.step);

    const tests_mod = b.createModule(.{ .root_source_file = b.path(source), .target = target, .optimize = optimize });
    tests_mod.addImport("engine", engine_mod);
    const tests = b.addTest(.{ .root_module = tests_mod });
    const run_tests = b.addRunArtifact(tests);
    b.step(test_step_name, b.fmt("Test the headless {s} plugin example", .{slug})).dependOn(&run_tests.step);
    return &run_tests.step;
}

fn addOcclusionFadeExample(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    engine_mod: *std.Build.Module,
    camera_mod: *std.Build.Module,
    render_3d_mod: *std.Build.Module,
) *std.Build.Step {
    const occlusion_fade_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/occlusion-fade/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    occlusion_fade_mod.addImport("engine", engine_mod);
    occlusion_fade_mod.addImport("camera", camera_mod);
    occlusion_fade_mod.addImport("render_3d", render_3d_mod);
    const exe = b.addExecutable(.{ .name = "occlusion-fade", .root_module = occlusion_fade_mod });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    b.step("run-occlusion-fade", "Run the headless occlusion-fade plugin example").dependOn(&run.step);

    const occlusion_fade_tests_mod = b.createModule(.{
        .root_source_file = b.path("examples/plugins/occlusion-fade/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    occlusion_fade_tests_mod.addImport("engine", engine_mod);
    occlusion_fade_tests_mod.addImport("camera", camera_mod);
    occlusion_fade_tests_mod.addImport("render_3d", render_3d_mod);
    const tests = b.addTest(.{ .root_module = occlusion_fade_tests_mod });
    const run_tests = b.addRunArtifact(tests);
    b.step("test-occlusion-fade", "Test the headless occlusion-fade plugin example").dependOn(&run_tests.step);
    return &run_tests.step;
}
