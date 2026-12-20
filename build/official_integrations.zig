//! Explicit maintainer integration composition. Never called by SDK consumers.
const std = @import("std");
const Modules = @import("modules.zig").Modules;

pub const Integrations = struct {
    character_dep: *std.Build.Dependency,
    python_dep: *std.Build.Dependency,
    markup_dep: *std.Build.Dependency,
    remote_dep: *std.Build.Dependency,
    navigation_dep: *std.Build.Dependency,
    navigation_mod: *std.Build.Module,
    navigation_test_mod: *std.Build.Module,
    zrecast_mod: *std.Build.Module,
    ui_markup_mod: *std.Build.Module,
    character_mod: *std.Build.Module,
    scripting_python_mod: *std.Build.Module,
    remote_mod: *std.Build.Module,
};

pub fn create(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mods: Modules) ?Integrations {
    const engine_mod = mods.engine_mod;
    const ui_core_mod = mods.ui_core_mod;
    const scene_mod = mods.scene_mod;
    const animation_mod = mods.animation_mod;
    const scripting_host_mod = mods.scripting_host_mod;
    const dev_tools_mod = mods.dev_tools_mod;
    const picking_mod = mods.picking_mod;
    const log_mod = mods.log_mod;
    const sources = b.lazyDependency("official_integrations", .{}) orelse return null;
    const character_dep = sources.builder.lazyDependency("character_pkg", .{ .@"source-only" = true }) orelse return null;
    const python_dep = sources.builder.lazyDependency("python_pkg", .{ .@"source-only" = true }) orelse return null;
    const markup_dep = sources.builder.lazyDependency("markup_pkg", .{ .@"source-only" = true }) orelse return null;
    const remote_dep = sources.builder.lazyDependency("remote_pkg", .{ .@"source-only" = true }) orelse return null;
    const navigation_dep = sources.builder.lazyDependency("navigation_pkg", .{ .@"source-only" = true }) orelse return null;

    const ui_markup_mod = b.createModule(.{
        .root_source_file = markup_dep.path("src/ui_markup.zig"),
        .target = target,
        .optimize = optimize,
    });
    ui_markup_mod.addImport("ui_core", ui_core_mod);

    const character_mod = b.createModule(.{
        .root_source_file = character_dep.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    character_mod.addImport("engine", engine_mod);
    character_mod.addImport("scene", scene_mod);
    character_mod.addImport("animation", animation_mod);

    // The Navigation source-only snapshot keeps zrecast as a local path dependency. Build its
    // actual provider module here so the SDK's official matrix can run the provider's own tests
    // against the SDK-owned module graph on every supported host.
    const zrecast_dep = navigation_dep.builder.dependency("zrecast", .{ .target = target, .optimize = optimize });
    const zrecast_mod = zrecast_dep.module("zrecast");
    const navigation_mod = b.createModule(.{
        .root_source_file = navigation_dep.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    navigation_mod.addImport("engine", engine_mod);
    navigation_mod.addImport("zengy", mods.zengy_mod);
    navigation_mod.addImport("character", character_mod);
    navigation_mod.addImport("zrecast", zrecast_mod);

    const navigation_test_mod = b.createModule(.{
        .root_source_file = navigation_dep.path("tests/navigation_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    navigation_test_mod.addImport("engine", engine_mod);
    navigation_test_mod.addImport("zengy", mods.zengy_mod);
    navigation_test_mod.addImport("character", character_mod);
    navigation_test_mod.addImport("navigation_recast", navigation_mod);
    navigation_test_mod.addImport("zrecast", zrecast_mod);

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

    const remote_mod = b.createModule(.{
        .root_source_file = remote_dep.path("src/remote.zig"),
        .target = target,
        .optimize = optimize,
    });
    remote_mod.addImport("engine", engine_mod);
    remote_mod.addImport("dev_tools", dev_tools_mod);
    remote_mod.addImport("picking", picking_mod);
    remote_mod.addImport("log", log_mod);

    return .{
        .character_dep = character_dep,
        .python_dep = python_dep,
        .markup_dep = markup_dep,
        .remote_dep = remote_dep,
        .navigation_dep = navigation_dep,
        .navigation_mod = navigation_mod,
        .navigation_test_mod = navigation_test_mod,
        .zrecast_mod = zrecast_mod,
        .ui_markup_mod = ui_markup_mod,
        .character_mod = character_mod,
        .scripting_python_mod = scripting_python_mod,
        .remote_mod = remote_mod,
    };
}
