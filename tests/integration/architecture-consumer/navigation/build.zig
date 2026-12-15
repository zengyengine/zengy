//! Consumer-owned composition factory for the `arch_navigation` community fixture.

const std = @import("std");

/// This package is intentionally composed by its consumer and has no standalone build products.
pub fn build(b: *std.Build) void {
    _ = b;
}

/// Builds the navigation module against the exact SDK and gameplay module selected by the game.
pub fn createZengyModule(
    b: *std.Build,
    package: *std.Build.Dependency,
    sdk: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    selected: *const std.StringHashMapUnmanaged(*std.Build.Module),
) *std.Build.Module {
    const gameplay = selected.get("arch_gameplay") orelse @panic("arch_navigation requires the selected arch_gameplay module");
    const module = b.createModule(.{
        .root_source_file = package.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    module.addImport("engine", sdk.module("engine"));
    module.addImport("arch_gameplay", gameplay);
    return module;
}
