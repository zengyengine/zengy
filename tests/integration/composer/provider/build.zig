const std = @import("std");

pub fn build(b: *std.Build) void {
    if (b.option(bool, "source-only", "Use the consumer's SDK") orelse false) return;
    @panic("Fixture must be composed by its consumer");
}

pub fn createZengyModule(b: *std.Build, package: *std.Build.Dependency, sdk: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, selected: *const std.StringHashMapUnmanaged(*std.Build.Module)) *std.Build.Module {
    _ = selected;
    const mod = b.createModule(.{
        .root_source_file = package.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("zengy", sdk.module("zengy"));
    mod.addImport("engine", sdk.module("engine"));
    return mod;
}
