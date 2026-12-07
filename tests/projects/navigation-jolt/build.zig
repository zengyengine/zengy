const std = @import("std");
const jolt_build = @import("physics_jolt");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zengy", .{ .target = target, .optimize = optimize, .@"sdk-only" = true });
    const navigation = b.dependency("navigation_recast", .{ .@"source-only" = true });
    const jolt = b.dependency("physics_jolt", .{ .@"source-only" = true });
    const recast = navigation.builder.dependency("zrecast", .{ .target = target, .optimize = optimize });
    const engine_mod = sdk.module("engine");
    const physics_mod = sdk.module("physics");
    const zengy_mod = sdk.module("zengy");
    const character = b.dependency("character", .{ .@"source-only" = true });
    const character_mod = b.createModule(.{
        .root_source_file = character.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    character_mod.addImport("engine", engine_mod);
    character_mod.addImport("scene", sdk.module("scene"));
    character_mod.addImport("animation", sdk.module("animation"));
    const nav_mod = b.createModule(.{
        .root_source_file = navigation.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    nav_mod.addImport("engine", engine_mod);
    nav_mod.addImport("zengy", zengy_mod);
    nav_mod.addImport("character", character_mod);
    nav_mod.addImport("zrecast", recast.module("zrecast"));
    const jolt_mod = jolt_build.createBackend(jolt.builder, target, optimize, engine_mod, physics_mod) orelse return;
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/navigation_jolt_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    test_module.addImport("engine", engine_mod);
    test_module.addImport("zengy", zengy_mod);
    test_module.addImport("physics", physics_mod);
    test_module.addImport("character", character_mod);
    test_module.addImport("navigation_recast", nav_mod);
    test_module.addImport("physics_jolt", jolt_mod);
    const tests = b.addTest(.{ .root_module = test_module });
    b.step("test", "Run navigation with Jolt character controller").dependOn(&b.addRunArtifact(tests).step);
}
