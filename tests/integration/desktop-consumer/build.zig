//! Standalone desktop-profile consumer, built from its own Zig package root.
const std = @import("std");
const sdk_build = @import("zengy");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wgpu_root = b.option([]const u8, "wgpu-root", "Path to the pinned wgpu-native SDK") orelse "../../../.deps/wgpu-native";
    const sdk = b.dependency("zengy", .{
        .target = target,
        .optimize = optimize,
        .@"sdk-only" = true,
        .@"zengy-profile" = "desktop",
        .@"wgpu-root" = wgpu_root,
    });
    const composition = b.createModule(.{
        .root_source_file = b.path("composition.zig"),
        .target = target,
        .optimize = optimize,
    });
    composition.addImport("zengy", sdk.module("zengy"));

    const runtime = sdk_build.createRuntime(b, sdk, composition, target, optimize, true);
    const install = b.addInstallArtifact(runtime, .{});
    b.getInstallStep().dependOn(&install.step);

    const run = b.addRunArtifact(runtime);
    run.setCwd(b.path("."));
    run.addArgs(&.{ "--headless", "--ticks", "1" });
    b.step("run", "Run the desktop-profile consumer in a one-tick smoke mode").dependOn(&run.step);
}
