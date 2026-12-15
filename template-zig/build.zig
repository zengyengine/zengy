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

    const game = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    game.addImport("zengy", sdk.module("zengy"));

    const exe = b.addExecutable(.{ .name = "my-game", .root_module = game });
    b.installArtifact(exe);
    b.step("run", "Run the headless game").dependOn(&b.addRunArtifact(exe).step);

    const tests = b.addTest(.{ .root_module = game });
    b.step("test", "Run game tests").dependOn(&b.addRunArtifact(tests).step);
}
