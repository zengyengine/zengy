//! Build configuration and consumer composition factory for the `arch_gameplay` fixture package.

const std = @import("std");

/// Builds the standalone module and unit tests when not evaluated in `-Dsource-only=true` mode.
pub fn build(b: *std.Build) void {
    if (b.option(bool, "source-only", "Expose source files without resolving SDK dependencies") orelse false) return;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.lazyDependency("zengy", .{
        .target = target,
        .optimize = optimize,
        .@"sdk-only" = true,
        .@"zengy-profile" = "headless",
    }) orelse return;

    const module = b.addModule("arch_gameplay", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    module.addImport("engine", sdk.module("engine"));

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    test_mod.addImport("engine", sdk.module("engine"));
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    b.step("test", "Run arch_gameplay unit tests").dependOn(&b.addRunArtifact(unit_tests).step);
}

/// Consumer-owned composition hook binding `arch_gameplay` against the shared SDK `engine` module.
pub fn createZengyModule(
    b: *std.Build,
    package: *std.Build.Dependency,
    sdk: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    selected: *const std.StringHashMapUnmanaged(*std.Build.Module),
) *std.Build.Module {
    _ = selected;
    const module = b.createModule(.{
        .root_source_file = package.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    module.addImport("engine", sdk.module("engine"));
    return module;
}
