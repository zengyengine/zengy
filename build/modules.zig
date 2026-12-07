//! Module graph: every reusable SDK module, provider and application-local module, wired once.
//! Consumers (`examples.zig`, `tools.zig`, `apps.zig`, `tests.zig`) receive the result as `Modules`.

const std = @import("std");

/// Modules shared by the other build files. Field names match the local names used in `create`.
pub const Modules = struct {
    character_dep: *std.Build.Dependency,
    python_dep: *std.Build.Dependency,
    markup_dep: *std.Build.Dependency,
    remote_dep: *std.Build.Dependency,
    navigation_dep: *std.Build.Dependency,
    engine_mod: *std.Build.Module,
    zengy_mod: *std.Build.Module,
    bootstrap_runtime_mod: *std.Build.Module,
    default_plugins_mod: *std.Build.Module,
    c_abi_mod: *std.Build.Module,
    window_mod: *std.Build.Module,
    graphics_mod: *std.Build.Module,
    ui_core_mod: *std.Build.Module,
    ui_markup_mod: *std.Build.Module,
    ui_widgets_mod: *std.Build.Module,
    ui_plume_mod: *std.Build.Module,
    scripting_host_mod: *std.Build.Module,
    assets_mod: *std.Build.Module,
    scene_mod: *std.Build.Module,
    prefab_mod: *std.Build.Module,
    physics_mod: *std.Build.Module,
    animation_mod: *std.Build.Module,
    character_mod: *std.Build.Module,
    toml_format_mod: *std.Build.Module,
    json_format_mod: *std.Build.Module,
    persistence_mod: *std.Build.Module,
    navigation_mod: *std.Build.Module,
    file_watcher_mod: *std.Build.Module,
    testing_sdk_mod: *std.Build.Module,
    scripting_python_mod: *std.Build.Module,
    input_mod: *std.Build.Module,
    input_haptics_mod: *std.Build.Module,
    camera_mod: *std.Build.Module,
    state_mod: *std.Build.Module,
    audio_mod: *std.Build.Module,
    audio_sdl3_mod: *std.Build.Module,
    render_3d_mod: *std.Build.Module,
    gizmos_mod: *std.Build.Module,
    shapes_mod: *std.Build.Module,
    dev_tools_mod: *std.Build.Module,
    picking_mod: *std.Build.Module,
    remote_mod: *std.Build.Module,
    log_mod: *std.Build.Module,
    window_sdl3_mod: *std.Build.Module,
    input_sdl3_mod: *std.Build.Module,
    zaudio_pkg_mod: *std.Build.Module,
    audio_zaudio_mod: *std.Build.Module,
    text_mod: *std.Build.Module,
    render_2d_mod: *std.Build.Module,
    prism_mod: *std.Build.Module,
    helios_mod: *std.Build.Module,
    draw_2d_mod: *std.Build.Module,
    gpu_3d_mod: *std.Build.Module,
    wgpu_gpu_mod: *std.Build.Module,
    graphics_wgpu_mod: *std.Build.Module,
    /// Resolved wgpu-native SDK root (`-Dwgpu-root`, default `.deps/wgpu-native`).
    wgpu_root: []const u8,
    /// Whether `webgpu.h` exists under `wgpu_root` at configure time.
    wgpu_present: bool,
    /// Fail step that steps needing the SDK depend on when it is missing.
    wgpu_missing: ?*std.Build.Step.Fail,
    /// Whether native desktop providers are part of the selected SDK profile.
    desktop_profile: bool,
};

/// Declares all modules and external dependency wiring for `target`/`optimize`.
pub fn create(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Modules {
    const selected_profile_name = b.option([]const u8, "zengy-profile", "SDK profile: headless or desktop") orelse "headless";
    const selected_profile = std.meta.stringToEnum(@import("../src/bootstrap/profiles.zig").Profile, selected_profile_name) orelse
        @panic("Invalid -Dzengy-profile value. Supported profiles: headless, desktop.");
    const profile_options = b.addOptions();
    profile_options.addOption([]const u8, "compiled_profile", selected_profile_name);

    const character_dep = b.dependency("character_pkg", .{ .@"source-only" = true });
    const python_dep = b.dependency("python_pkg", .{ .@"source-only" = true });
    const markup_dep = b.dependency("markup_pkg", .{ .@"source-only" = true });
    const remote_dep = b.dependency("remote_pkg", .{ .@"source-only" = true });
    const navigation_dep = b.dependency("navigation_pkg", .{ .@"source-only" = true });

    // Legacy headless core SDK module ("engine").
    const engine_mod = b.addModule("engine", .{
        .root_source_file = b.path("src/engine.zig"),
        .target = target,
        .optimize = optimize,
    });

    const zengy_mod = b.addModule("zengy", .{
        .root_source_file = b.path(if (selected_profile == .desktop) "src/zengy.zig" else "src/zengy_headless.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Translate C ABI header for layout & compatibility tests
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("include/engine_extension.h"),
        .target = target,
        .optimize = optimize,
    });
    const c_abi_mod = translate_c.createModule();

    // Optional packages (Phases 5-13)
    const window_mod = b.addModule("window", .{
        .root_source_file = b.path("src/platform/window/window.zig"),
        .target = target,
        .optimize = optimize,
    });
    window_mod.addImport("engine", engine_mod);

    const graphics_mod = b.addModule("graphics", .{
        .root_source_file = b.path("src/renderer/gpu/graphics.zig"),
        .target = target,
        .optimize = optimize,
    });
    graphics_mod.addImport("engine", engine_mod);

    const ui_core_mod = b.addModule("ui_core", .{
        .root_source_file = b.path("src/ui/ui_core.zig"),
        .target = target,
        .optimize = optimize,
    });
    ui_core_mod.addImport("engine", engine_mod);
    ui_core_mod.addImport("graphics", graphics_mod);

    const ui_markup_mod = b.createModule(.{
        .root_source_file = markup_dep.path("src/ui_markup.zig"),
        .target = target,
        .optimize = optimize,
    });
    ui_markup_mod.addImport("ui_core", ui_core_mod);

    const ui_widgets_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/widgets/ui_widgets.zig"),
        .target = target,
        .optimize = optimize,
    });
    ui_widgets_mod.addImport("engine", engine_mod);
    ui_widgets_mod.addImport("window", window_mod);
    ui_widgets_mod.addImport("graphics", graphics_mod);
    ui_widgets_mod.addImport("ui_core", ui_core_mod);

    const ui_plume_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/plume/ui_plume.zig"),
        .target = target,
        .optimize = optimize,
    });
    ui_plume_mod.addImport("engine", engine_mod);
    ui_plume_mod.addImport("window", window_mod);
    ui_plume_mod.addImport("graphics", graphics_mod);
    ui_plume_mod.addImport("ui_core", ui_core_mod);
    ui_plume_mod.addImport("ui_widgets", ui_widgets_mod);

    const scripting_host_mod = b.addModule("scripting_host", .{
        .root_source_file = b.path("src/scripting/scripting_host.zig"),
        .target = target,
        .optimize = optimize,
    });
    scripting_host_mod.addImport("engine", engine_mod);

    const assets_mod = b.createModule(.{
        .root_source_file = b.path("src/assets/assets.zig"),
        .target = target,
        .optimize = optimize,
    });
    assets_mod.addImport("engine", engine_mod);

    const scene_mod = b.addModule("scene", .{
        .root_source_file = b.path("src/scene/scene.zig"),
        .target = target,
        .optimize = optimize,
    });
    scene_mod.addImport("engine", engine_mod);
    scene_mod.addImport("assets", assets_mod);

    const prefab_mod = b.createModule(.{
        .root_source_file = b.path("src/scene/prefab/prefab.zig"),
        .target = target,
        .optimize = optimize,
    });
    prefab_mod.addImport("engine", engine_mod);
    prefab_mod.addImport("assets", assets_mod);

    const physics_mod = b.addModule("physics", .{
        .root_source_file = b.path("src/physics/physics.zig"),
        .target = target,
        .optimize = optimize,
    });
    physics_mod.addImport("engine", engine_mod);
    physics_mod.addImport("scene", scene_mod);

    const animation_mod = b.addModule("animation", .{
        .root_source_file = b.path("src/animation/animation.zig"),
        .target = target,
        .optimize = optimize,
    });
    animation_mod.addImport("engine", engine_mod);
    animation_mod.addImport("scene", scene_mod);
    animation_mod.addImport("assets", assets_mod);

    const character_mod = b.addModule("character", .{
        .root_source_file = character_dep.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    character_mod.addImport("engine", engine_mod);
    character_mod.addImport("scene", scene_mod);
    character_mod.addImport("animation", animation_mod);

    // External dependencies (validated for Zig 0.17.1)
    const z_toml_dep = b.dependency("z_toml", .{
        .target = target,
        .optimize = optimize,
    });
    const lookout_dep = b.dependency("lookout", .{
        .target = target,
        .optimize = optimize,
    });
    const yyjson_dep = b.dependency("yyjson", .{});

    const translate_yyjson = b.addTranslateC(.{
        .root_source_file = yyjson_dep.path("src/yyjson.h"),
        .target = target,
        .optimize = optimize,
    });
    const yyjson_c_mod = translate_yyjson.createModule();
    yyjson_c_mod.addIncludePath(yyjson_dep.path("src"));
    yyjson_c_mod.addCSourceFile(.{
        .file = yyjson_dep.path("src/yyjson.c"),
        .flags = &.{"-std=c11"},
    });

    const toml_format_mod = b.createModule(.{
        .root_source_file = b.path("src/serialization/toml/toml_format.zig"),
        .target = target,
        .optimize = optimize,
    });
    toml_format_mod.addImport("engine", engine_mod);
    toml_format_mod.addImport("toml", z_toml_dep.module("toml"));

    const json_format_mod = b.createModule(.{
        .root_source_file = b.path("src/serialization/json/json_format.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    json_format_mod.addImport("engine", engine_mod);
    json_format_mod.addImport("yyjson_c", yyjson_c_mod);

    const persistence_mod = b.createModule(.{
        .root_source_file = b.path("src/serialization/persistence.zig"),
        .target = target,
        .optimize = optimize,
    });
    persistence_mod.addImport("engine", engine_mod);

    const navigation_mod = b.createModule(.{
        .root_source_file = b.path("src/navigation/navigation.zig"),
        .target = target,
        .optimize = optimize,
    });

    const file_watcher_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/filesystem/file_watcher.zig"),
        .target = target,
        .optimize = optimize,
    });
    file_watcher_mod.addImport("engine", engine_mod);
    file_watcher_mod.addImport("lookout", lookout_dep.module("lookout"));

    const testing_sdk_mod = b.addModule("zengy_testing", .{
        .root_source_file = b.path("src/testing/testing_sdk.zig"),
        .target = target,
        .optimize = optimize,
    });
    testing_sdk_mod.addImport("engine", engine_mod);
    testing_sdk_mod.addImport("window", window_mod);
    testing_sdk_mod.addImport("graphics", graphics_mod);
    testing_sdk_mod.addImport("ui_core", ui_core_mod);
    testing_sdk_mod.addImport("toml_format", toml_format_mod);

    // PocketPy v2.2.0 (MIT) vendored in the official scripting-python package.
    const pocketpy_c_mod = blk: {
        const translate_pocketpy = b.addTranslateC(.{
            .root_source_file = python_dep.path("src/pocketpy_bundle.h"),
            .target = target,
            .optimize = optimize,
        });
        translate_pocketpy.addIncludePath(python_dep.path("third_party/pocketpy"));
        const mod = translate_pocketpy.createModule();
        mod.addIncludePath(python_dep.path("third_party/pocketpy"));
        mod.addCSourceFile(.{
            .file = python_dep.path("third_party/pocketpy/pocketpy.c"),
            .flags = &.{ "-std=c11", "-DPK_ENABLE_OS=0" },
        });
        // PocketPy's `socket` module uses Winsock on Windows.
        if (target.result.os.tag == .windows) mod.linkSystemLibrary("ws2_32", .{});
        break :blk mod;
    };

    const scripting_python_mod = b.createModule(.{
        .root_source_file = python_dep.path("src/scripting_python.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    scripting_python_mod.addImport("engine", engine_mod);
    scripting_python_mod.addImport("scripting_host", scripting_host_mod);
    scripting_python_mod.addImport("pocketpy_c", pocketpy_c_mod);

    const default_plugins_mod = b.createModule(.{
        .root_source_file = b.path("src/bootstrap/default_modules.zig"),
        .target = target,
        .optimize = optimize,
    });
    default_plugins_mod.addImport("engine", engine_mod);
    default_plugins_mod.addImport("window", window_mod);
    default_plugins_mod.addImport("graphics", graphics_mod);
    default_plugins_mod.addImport("ui_core", ui_core_mod);
    default_plugins_mod.addImport("assets", assets_mod);
    default_plugins_mod.addImport("scene", scene_mod);
    default_plugins_mod.addImport("prefab", prefab_mod);
    default_plugins_mod.addImport("physics", physics_mod);
    default_plugins_mod.addImport("animation", animation_mod);
    default_plugins_mod.addImport("scripting_host", scripting_host_mod);
    default_plugins_mod.addImport("toml_format", toml_format_mod);
    default_plugins_mod.addImport("json_format", json_format_mod);

    const input_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/input/input.zig"),
        .target = target,
        .optimize = optimize,
    });
    input_mod.addImport("engine", engine_mod);
    input_mod.addImport("window", window_mod);

    const input_haptics_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/input/haptics/haptics.zig"),
        .target = target,
        .optimize = optimize,
    });
    input_haptics_mod.addImport("engine", engine_mod);

    const camera_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/camera/camera.zig"),
        .target = target,
        .optimize = optimize,
    });
    camera_mod.addImport("engine", engine_mod);

    const state_mod = b.createModule(.{
        .root_source_file = b.path("src/core/state/state.zig"),
        .target = target,
        .optimize = optimize,
    });
    state_mod.addImport("engine", engine_mod);

    const audio_mod = b.createModule(.{
        .root_source_file = b.path("src/audio/audio.zig"),
        .target = target,
        .optimize = optimize,
    });
    audio_mod.addImport("engine", engine_mod);

    default_plugins_mod.addImport("camera", camera_mod);
    default_plugins_mod.addImport("input", input_mod);
    default_plugins_mod.addImport("input_haptics", input_haptics_mod);
    default_plugins_mod.addImport("state", state_mod);
    default_plugins_mod.addImport("audio", audio_mod);
    camera_mod.addImport("graphics", graphics_mod);
    camera_mod.addImport("input", input_mod);
    camera_mod.addImport("scene", scene_mod);

    const render_3d_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/render_3d/render_3d.zig"),
        .target = target,
        .optimize = optimize,
    });
    render_3d_mod.addImport("engine", engine_mod);
    render_3d_mod.addImport("camera", camera_mod);
    render_3d_mod.addImport("scene", scene_mod);
    render_3d_mod.addImport("assets", assets_mod);
    render_3d_mod.addImport("animation", animation_mod);

    const gizmos_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/gizmos/gizmos.zig"),
        .target = target,
        .optimize = optimize,
    });
    gizmos_mod.addImport("engine", engine_mod);
    gizmos_mod.addImport("camera", camera_mod);

    const shapes_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/geometry/shapes.zig"),
        .target = target,
        .optimize = optimize,
    });
    shapes_mod.addImport("engine", engine_mod);
    shapes_mod.addImport("render_3d", render_3d_mod);

    const dev_tools_mod = b.addModule("dev_tools", .{
        .root_source_file = b.path("src/diagnostics/dev_tools.zig"),
        .target = target,
        .optimize = optimize,
    });
    dev_tools_mod.addImport("engine", engine_mod);

    const picking_mod = b.addModule("picking", .{
        .root_source_file = b.path("src/interaction/picking/picking.zig"),
        .target = target,
        .optimize = optimize,
    });
    picking_mod.addImport("engine", engine_mod);
    picking_mod.addImport("camera", camera_mod);
    picking_mod.addImport("input", input_mod);
    picking_mod.addImport("render_3d", render_3d_mod);

    const remote_mod = b.createModule(.{
        .root_source_file = remote_dep.path("src/remote.zig"),
        .target = target,
        .optimize = optimize,
    });
    const log_mod = b.addModule("log", .{
        .root_source_file = b.path("src/diagnostics/logging/log.zig"),
        .target = target,
        .optimize = optimize,
    });
    log_mod.addImport("engine", engine_mod);

    const prism_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/prism/prism.zig"),
        .target = target,
        .optimize = optimize,
    });
    prism_mod.addImport("engine", engine_mod);
    prism_mod.addImport("graphics", graphics_mod);

    const helios_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/helios/helios.zig"),
        .target = target,
        .optimize = optimize,
    });
    helios_mod.addImport("engine", engine_mod);
    helios_mod.addImport("prism", prism_mod);

    remote_mod.addImport("engine", engine_mod);
    remote_mod.addImport("dev_tools", dev_tools_mod);
    remote_mod.addImport("picking", picking_mod);
    remote_mod.addImport("log", log_mod);

    // SDL 3.4.20 (zlib) vendored in third_party/sdl3 (Windows x64 binaries).
    const sdl3_c_mod = blk: {
        const translate_sdl3 = b.addTranslateC(.{
            .root_source_file = b.path("src/platform/backends/sdl3/sdl3_bundle.h"),
            .target = target,
            .optimize = optimize,
        });
        translate_sdl3.addIncludePath(b.path("third_party/sdl3/include"));
        const mod = translate_sdl3.createModule();
        mod.addIncludePath(b.path("third_party/sdl3/include"));
        mod.addLibraryPath(b.path("third_party/sdl3/lib/x64"));
        mod.linkSystemLibrary("SDL3", .{});
        break :blk mod;
    };

    const window_sdl3_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/backends/sdl3/window_sdl3.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    window_sdl3_mod.addImport("engine", engine_mod);
    window_sdl3_mod.addImport("window", window_mod);
    window_sdl3_mod.addImport("sdl3_c", sdl3_c_mod);

    const input_sdl3_mod = b.createModule(.{
        .root_source_file = b.path("src/platform/backends/sdl3/input/input_sdl3.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    input_sdl3_mod.addImport("engine", engine_mod);
    input_sdl3_mod.addImport("input", input_mod);
    input_sdl3_mod.addImport("input_haptics", input_haptics_mod);
    input_sdl3_mod.addImport("sdl3_c", sdl3_c_mod);

    const audio_sdl3_mod = b.createModule(.{
        .root_source_file = b.path("src/audio/backends/sdl3/audio_sdl3.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    audio_sdl3_mod.addImport("engine", engine_mod);
    audio_sdl3_mod.addImport("audio", audio_mod);
    audio_sdl3_mod.addImport("sdl3_c", sdl3_c_mod);

    const zaudio_dep = b.dependency("zaudio", .{
        .target = target,
        .optimize = optimize,
    });
    const zaudio_pkg_mod = zaudio_dep.module("root");
    const miniaudio_lib = zaudio_dep.artifact("miniaudio");

    const audio_zaudio_mod = b.createModule(.{
        .root_source_file = b.path("src/audio/backends/zaudio/audio_zaudio.zig"),
        .target = target,
        .optimize = optimize,
    });
    audio_zaudio_mod.addImport("engine", engine_mod);
    audio_zaudio_mod.addImport("audio", audio_mod);
    audio_zaudio_mod.addImport("zaudio", zaudio_pkg_mod);
    audio_zaudio_mod.linkLibrary(miniaudio_lib);

    const text_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/text/text.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    text_mod.addIncludePath(b.path("src/renderer/text/src"));
    text_mod.addCSourceFile(.{
        .file = b.path("src/renderer/text/ttf_impl.c"),
        .flags = &.{"-O2"},
    });
    text_mod.addImport("graphics", graphics_mod);

    const render_2d_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/render_2d/render_2d.zig"),
        .target = target,
        .optimize = optimize,
    });
    render_2d_mod.addImport("engine", engine_mod);
    render_2d_mod.addImport("graphics", graphics_mod);
    render_2d_mod.addImport("scene", scene_mod);
    render_2d_mod.addImport("camera", camera_mod);

    // GPU executor for draw commands and sprite quads. Needs only the neutral graphics contract + text atlases.
    // GPU renderer for unlit meshes and gizmos (neutral graphics contract only).
    const gpu_3d_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/render_3d/gpu/gpu_3d.zig"),
        .target = target,
        .optimize = optimize,
    });
    gpu_3d_mod.addImport("engine", engine_mod);
    gpu_3d_mod.addImport("graphics", graphics_mod);
    gpu_3d_mod.addImport("gizmos", gizmos_mod);
    gpu_3d_mod.addImport("render_3d", render_3d_mod);
    gpu_3d_mod.addImport("dev_tools", dev_tools_mod);
    gpu_3d_mod.addImport("prism", prism_mod);

    const draw_2d_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/render_2d/draw_2d.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    draw_2d_mod.addImport("engine", engine_mod);
    draw_2d_mod.addImport("graphics", graphics_mod);
    draw_2d_mod.addImport("text", text_mod);

    // wgpu-native is the engine's graphics foundation. `tools/wgpu/install_wgpu.py` installs the pinned SDK into
    // `.deps/wgpu-native`; `-Dwgpu-root` points at another copy. Headless tests never need it.
    const wgpu_root: []const u8 = b.option([]const u8, "wgpu-root", "Absolute path to the wgpu-native v27.0.4.1 SDK (default: .deps/wgpu-native)") orelse ".deps/wgpu-native";
    const wgpu_present = if (std.Io.Dir.cwd().access(b.graph.io, b.pathJoin(&.{ wgpu_root, "include", "webgpu", "webgpu.h" }), .{})) |_| true else |_| false;
    // Steps that need the SDK depend on this so a missing SDK produces one clear message instead of a header error.
    const wgpu_missing: ?*std.Build.Step.Fail = if (wgpu_present) null else b.addFail("wgpu-native SDK not found. Run `python tools/wgpu/install_wgpu.py --output .deps/wgpu-native` (or pass -Dwgpu-root=<path>).");
    const wgpu_include: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ wgpu_root, "include" }) };
    const wgpu_lib: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ wgpu_root, "lib" }) };

    // Typed access to the pinned webgpu.h/wgpu.h for the Zig resource layer.
    const translate_wgpu = b.addTranslateC(.{
        .root_source_file = b.path("src/renderer/gpu/wgpu/wgpu_c.h"),
        .target = target,
        .optimize = optimize,
    });
    translate_wgpu.addIncludePath(wgpu_include);
    const wgpu_c_mod = translate_wgpu.createModule();

    // Native device layer: the C bridge (surface/swapchain) plus the Zig implementation of
    // `graphics.gpu.GpuDevice`. Owns every wgpu-native call so renderers never see WGPU* types.
    const wgpu_gpu_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/gpu/wgpu/gpu_device.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wgpu_gpu_mod.addImport("graphics", graphics_mod);
    wgpu_gpu_mod.addImport("wgpu_c", wgpu_c_mod);
    wgpu_gpu_mod.addIncludePath(b.path("third_party/sdl3/include"));
    wgpu_gpu_mod.addLibraryPath(b.path("third_party/sdl3/lib/x64"));
    wgpu_gpu_mod.linkSystemLibrary("SDL3", .{});
    wgpu_gpu_mod.addIncludePath(wgpu_include);
    wgpu_gpu_mod.addLibraryPath(wgpu_lib);
    wgpu_gpu_mod.addCSourceFiles(.{
        .files = &.{"src/renderer/gpu/wgpu/bridge.c"},
        .flags = &.{"-std=c11"},
    });
    wgpu_gpu_mod.linkSystemLibrary("wgpu_native", .{ .preferred_link_mode = .dynamic });

    const graphics_wgpu_mod = b.createModule(.{
        .root_source_file = b.path("src/renderer/gpu/wgpu/graphics_wgpu.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    graphics_wgpu_mod.addImport("engine", engine_mod);
    graphics_wgpu_mod.addImport("graphics", graphics_mod);
    graphics_wgpu_mod.addImport("window_sdl3", window_sdl3_mod);
    graphics_wgpu_mod.addImport("wgpu_gpu", wgpu_gpu_mod);

    const bootstrap_profiles_mod = b.createModule(.{
        .root_source_file = b.path("src/bootstrap/profiles.zig"),
        .target = target,
        .optimize = optimize,
    });

    const bootstrap_renderer_mod = b.createModule(.{
        .root_source_file = b.path("src/bootstrap/renderer.zig"),
        .target = target,
        .optimize = optimize,
    });
    bootstrap_renderer_mod.addImport("engine", engine_mod);
    bootstrap_renderer_mod.addImport("bootstrap_profiles", bootstrap_profiles_mod);
    if (selected_profile == .desktop) {
        bootstrap_renderer_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
        bootstrap_renderer_mod.addImport("draw_2d", draw_2d_mod);
        bootstrap_renderer_mod.addImport("render_2d", render_2d_mod);
        bootstrap_renderer_mod.addImport("gpu_3d", gpu_3d_mod);
        bootstrap_renderer_mod.addImport("render_3d", render_3d_mod);
        bootstrap_renderer_mod.addImport("prism", prism_mod);
        bootstrap_renderer_mod.addImport("helios", helios_mod);
        bootstrap_renderer_mod.addImport("ui_widgets", ui_widgets_mod);
        bootstrap_renderer_mod.addImport("ui_plume", ui_plume_mod);
        bootstrap_renderer_mod.addImport("gizmos", gizmos_mod);
        bootstrap_renderer_mod.addImport("shapes", shapes_mod);
        bootstrap_renderer_mod.addImport("dev_tools", dev_tools_mod);
        bootstrap_renderer_mod.addImport("picking", picking_mod);
    }

    const bootstrap_runtime_mod = b.createModule(.{
        .root_source_file = b.path(if (selected_profile == .desktop) "src/bootstrap/runtime.zig" else "src/bootstrap/runtime_headless.zig"),
        .target = target,
        .optimize = optimize,
    });
    bootstrap_runtime_mod.addOptions("build_options", profile_options);
    bootstrap_runtime_mod.addImport("engine", engine_mod);
    bootstrap_runtime_mod.addImport("default_plugins", default_plugins_mod);
    bootstrap_runtime_mod.addImport("bootstrap_renderer", bootstrap_renderer_mod);
    bootstrap_runtime_mod.addImport("bootstrap_profiles", bootstrap_profiles_mod);
    if (selected_profile == .desktop) {
        bootstrap_runtime_mod.addImport("window_sdl3", window_sdl3_mod);
        bootstrap_runtime_mod.addImport("input", input_mod);
        bootstrap_runtime_mod.addImport("input_haptics", input_haptics_mod);
        bootstrap_runtime_mod.addImport("input_sdl3", input_sdl3_mod);
    }

    zengy_mod.addImport("engine", engine_mod);
    zengy_mod.addImport("bootstrap_runtime", bootstrap_runtime_mod);
    zengy_mod.addImport("window", window_mod);
    zengy_mod.addImport("graphics", graphics_mod);
    zengy_mod.addImport("assets", assets_mod);
    zengy_mod.addImport("scene", scene_mod);
    zengy_mod.addImport("prefab", prefab_mod);
    zengy_mod.addImport("physics", physics_mod);
    zengy_mod.addImport("animation", animation_mod);
    zengy_mod.addImport("ui_core", ui_core_mod);
    zengy_mod.addImport("ui_markup", ui_markup_mod);
    zengy_mod.addImport("ui_widgets", ui_widgets_mod);
    zengy_mod.addImport("ui_plume", ui_plume_mod);
    zengy_mod.addImport("scripting_host", scripting_host_mod);
    zengy_mod.addImport("scripting_python", scripting_python_mod);
    zengy_mod.addImport("toml_format", toml_format_mod);
    zengy_mod.addImport("json_format", json_format_mod);
    zengy_mod.addImport("persistence", persistence_mod);
    zengy_mod.addImport("navigation", navigation_mod);
    zengy_mod.addImport("input", input_mod);
    zengy_mod.addImport("input_haptics", input_haptics_mod);
    zengy_mod.addImport("camera", camera_mod);
    zengy_mod.addImport("state", state_mod);
    zengy_mod.addImport("audio", audio_mod);
    zengy_mod.addImport("render_3d", render_3d_mod);
    zengy_mod.addImport("gizmos", gizmos_mod);
    zengy_mod.addImport("shapes", shapes_mod);
    zengy_mod.addImport("dev_tools", dev_tools_mod);
    zengy_mod.addImport("picking", picking_mod);
    zengy_mod.addImport("remote", remote_mod);
    zengy_mod.addImport("log", log_mod);
    zengy_mod.addImport("testing", testing_sdk_mod);
    zengy_mod.addImport("file_watcher", file_watcher_mod);
    zengy_mod.addImport("text", text_mod);
    zengy_mod.addImport("render_2d", render_2d_mod);
    zengy_mod.addImport("prism", prism_mod);
    zengy_mod.addImport("helios", helios_mod);
    if (selected_profile == .desktop) {
        zengy_mod.addImport("window_sdl3", window_sdl3_mod);
        zengy_mod.addImport("input_sdl3", input_sdl3_mod);
        zengy_mod.addImport("audio_zaudio", audio_zaudio_mod);
        zengy_mod.addImport("audio_sdl3", audio_sdl3_mod);
        zengy_mod.addImport("draw_2d", draw_2d_mod);
        zengy_mod.addImport("gpu_3d", gpu_3d_mod);
        zengy_mod.addImport("wgpu_gpu", wgpu_gpu_mod);
        zengy_mod.addImport("graphics_wgpu", graphics_wgpu_mod);
    }

    return .{
        .character_dep = character_dep,
        .python_dep = python_dep,
        .markup_dep = markup_dep,
        .remote_dep = remote_dep,
        .navigation_dep = navigation_dep,
        .engine_mod = engine_mod,
        .zengy_mod = zengy_mod,
        .bootstrap_runtime_mod = bootstrap_runtime_mod,
        .default_plugins_mod = default_plugins_mod,
        .c_abi_mod = c_abi_mod,
        .window_mod = window_mod,
        .graphics_mod = graphics_mod,
        .ui_core_mod = ui_core_mod,
        .ui_markup_mod = ui_markup_mod,
        .ui_widgets_mod = ui_widgets_mod,
        .ui_plume_mod = ui_plume_mod,
        .scripting_host_mod = scripting_host_mod,
        .assets_mod = assets_mod,
        .scene_mod = scene_mod,
        .prefab_mod = prefab_mod,
        .physics_mod = physics_mod,
        .animation_mod = animation_mod,
        .character_mod = character_mod,
        .toml_format_mod = toml_format_mod,
        .json_format_mod = json_format_mod,
        .persistence_mod = persistence_mod,
        .navigation_mod = navigation_mod,
        .file_watcher_mod = file_watcher_mod,
        .testing_sdk_mod = testing_sdk_mod,
        .scripting_python_mod = scripting_python_mod,
        .input_mod = input_mod,
        .input_haptics_mod = input_haptics_mod,
        .camera_mod = camera_mod,
        .state_mod = state_mod,
        .audio_mod = audio_mod,
        .audio_sdl3_mod = audio_sdl3_mod,
        .render_3d_mod = render_3d_mod,
        .gizmos_mod = gizmos_mod,
        .shapes_mod = shapes_mod,
        .dev_tools_mod = dev_tools_mod,
        .picking_mod = picking_mod,
        .remote_mod = remote_mod,
        .log_mod = log_mod,
        .window_sdl3_mod = window_sdl3_mod,
        .input_sdl3_mod = input_sdl3_mod,
        .zaudio_pkg_mod = zaudio_pkg_mod,
        .audio_zaudio_mod = audio_zaudio_mod,
        .text_mod = text_mod,
        .render_2d_mod = render_2d_mod,
        .prism_mod = prism_mod,
        .helios_mod = helios_mod,
        .draw_2d_mod = draw_2d_mod,
        .gpu_3d_mod = gpu_3d_mod,
        .wgpu_gpu_mod = wgpu_gpu_mod,
        .graphics_wgpu_mod = graphics_wgpu_mod,
        .wgpu_root = wgpu_root,
        .wgpu_present = wgpu_present,
        .wgpu_missing = wgpu_missing,
        .desktop_profile = selected_profile == .desktop,
    };
}
