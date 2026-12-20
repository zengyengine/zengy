//! Clean, standalone Zig consumer of the public GPU plugin SDK.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zengy", .{
        .target = target,
        .optimize = optimize,
        .@"sdk-only" = true,
        .@"zengy-profile" = "headless",
    });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("engine", sdk.module("engine"));
    mod.addImport("graphics", sdk.module("graphics"));
    mod.addImport("prism", sdk.module("prism"));
    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Validate public SDK render extension hooks without private imports").dependOn(&b.addRunArtifact(tests).step);
}
