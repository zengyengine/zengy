const std = @import("std");
const distribution = @import("build/distribution.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zengy", .{
        .target = target,
        .optimize = optimize,
        .@"sdk-only" = true,
        .@"zengy-profile" = "headless",
    });

    const game = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    game.addImport("zengy", sdk.module("zengy"));

    const exe = b.addExecutable(.{ .name = "my-game", .root_module = game });
    b.installArtifact(exe);
    b.step("run", "Run the headless game").dependOn(&b.addRunArtifact(exe).step);

    distribution.add(b, &.{
        .{ .source = b.path("LICENSE"), .destination = "LICENSE" },
        .{ .source = sdk.path("LICENSE"), .destination = "licenses/Zengy.txt" },
        .{ .source = sdk.path("third_party/sdl3/LICENSE.txt"), .destination = "licenses/SDL3.txt" },
        .{ .source = sdk.path("third_party/wgpu/LICENSE-MIT.txt"), .destination = "licenses/wgpu-native-MIT.txt" },
        .{ .source = sdk.path("third_party/wgpu/LICENSE-APACHE.txt"), .destination = "licenses/wgpu-native-APACHE.txt" },
        // Add selected provider binaries and notices from their dependency LazyPaths.
    }, &.{
        .{ .source = b.path("assets"), .destination = "assets" },
        .{ .source = b.path("licenses"), .destination = "licenses" },
    });
    b.step("dist", "Stage the project-owned game distribution in zig-out").dependOn(b.getInstallStep());

    const tests = b.addTest(.{ .root_module = game });
    const helper_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("build/distribution.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const test_step = b.step("test", "Run game and distribution helper tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(helper_tests).step);
}
