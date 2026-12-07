const std = @import("std");
const sdk_build = @import("zengy");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zengy", .{ .target = target, .optimize = optimize, .@"sdk-only" = true });
    const composition = b.createModule(.{
        .root_source_file = b.path("composition.zig"),
        .target = target,
        .optimize = optimize,
    });
    composition.addImport("zengy", sdk.module("zengy"));
    const runtime = sdk_build.createRuntime(b, sdk, composition, target, optimize, false);
    b.step("runtime", "Install the project-owned runtime").dependOn(&b.addInstallArtifact(runtime, .{}).step);
    const run = b.addRunArtifact(runtime);
    run.setCwd(b.path("."));
    run.addArgs(&.{ "--ticks", "1" });
    b.step("run", "Run a project-selected third-party scripting provider").dependOn(&run.step);
}
