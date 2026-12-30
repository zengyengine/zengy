const std = @import("std");
const distribution = @import("build/distribution.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.dependency("zengy", .{
        .target = target,
        .optimize = optimize,
        .@"sdk-only" = true,
        .@"zengy-profile" = "desktop",
    });

    const game = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const window = sdk.module("zengy").import_table.get("window_sdl3").?;
    const sdk_modules = sdk.module("zengy").import_table;
    game.addImport("ui_core", sdk.module("ui_core"));
    game.addImport("persistence", sdk_modules.get("persistence").?);
    game.addImport("audio", sdk_modules.get("audio").?);
    game.addImport("audio_sdl3", sdk_modules.get("audio_sdl3").?);
    game.addImport("input", sdk_modules.get("input").?);
    game.addImport("input_sdl3", sdk_modules.get("input_sdl3").?);
    game.addImport("window", window.import_table.get("window").?);
    game.addImport("engine", sdk.module("engine"));
    game.addImport("window_sdl3", window);
    game.addImport("sdl3_c", window.import_table.get("sdl3_c").?);

    const exe = b.addExecutable(.{ .name = "my-game", .root_module = game });
    b.installArtifact(exe);
    if (target.result.os.tag == .windows) {
        if (sdk.builder.lazyDependency("sdl3_win64", .{})) |sdl| {
            b.getInstallStep().dependOn(&b.addInstallBinFile(sdl.path("SDL3.dll"), "SDL3.dll").step);
        }
    }
    const run = if (target.result.os.tag == .windows) blk: {
        const installed = b.addSystemCommand(&.{"zig-out/bin/my-game.exe"});
        installed.setCwd(b.path("."));
        installed.step.dependOn(b.getInstallStep());
        break :blk installed;
    } else b.addRunArtifact(exe);
    if (b.option(bool, "smoke", "Verify a rendered frame and exit") orelse false) run.addArg("--smoke");
    b.step("run", "Play the desktop starter").dependOn(&run.step);

    distribution.add(b, &.{
        .{ .source = b.path("LICENSE"), .destination = "LICENSE" },
        .{ .source = sdk.path("LICENSE"), .destination = "licenses/Zengy.txt" },
        .{ .source = sdk.path("third_party/sdl3/LICENSE.txt"), .destination = "licenses/SDL3.txt" },
        .{ .source = sdk.path("third_party/stb_vorbis/LICENSE.txt"), .destination = "licenses/stb_vorbis.txt" },
        .{ .source = sdk.path("third_party/wgpu/LICENSE-MIT.txt"), .destination = "licenses/wgpu-native-MIT.txt" },
        .{ .source = sdk.path("third_party/wgpu/LICENSE-APACHE.txt"), .destination = "licenses/wgpu-native-APACHE.txt" },
        // Add selected provider binaries and notices from their dependency LazyPaths.
    }, &.{
        .{ .source = b.path("assets"), .destination = "assets" },
        .{ .source = b.path("licenses"), .destination = "licenses" },
    });
    b.step("dist", "Stage the project-owned game distribution in zig-out").dependOn(b.getInstallStep());

    const test_module = b.createModule(.{ .root_source_file = b.path("src/game.zig"), .target = target, .optimize = optimize });
    test_module.addImport("ui_core", sdk.module("ui_core"));
    test_module.addImport("persistence", sdk_modules.get("persistence").?);
    test_module.addImport("input", sdk_modules.get("input").?);
    test_module.addImport("window", window.import_table.get("window").?);
    test_module.addImport("engine", sdk.module("engine"));
    const tests = b.addTest(.{ .root_module = test_module });
    const helper_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("build/distribution.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const test_step = b.step("test", "Run game and distribution helper tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(helper_tests).step);
}
