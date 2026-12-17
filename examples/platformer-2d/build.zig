// Build script for the 2D Platformer game example.
// Demonstrates selecting only the lightweight Zengy modules needed for 2D (no 3D/wgpu overhead),
// running pure-Zig headless gameplay tests (`zig build test`), and staging a distribution (`zig build dist`).

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Pull the Zengy SDK dependency using the `desktop` profile so SDL3 windowing is available.
    // Unused modules (like 3D rendering or audio) are never compiled into the final game binary.
    const sdk = b.dependency("zengy", .{
        .target = target,
        .optimize = optimize,
        .@"sdk-only" = true,
        .@"zengy-profile" = "desktop",
    });
    const zengy_mod = sdk.module("zengy");
    const engine_mod = sdk.module("engine");
    const window_sdl3_mod = zengy_mod.import_table.get("window_sdl3").?;
    const sdl3_c_mod = window_sdl3_mod.import_table.get("sdl3_c").?;
    const toml_format_mod = zengy_mod.import_table.get("toml_format").?;
    const scripting_host_mod = zengy_mod.import_table.get("scripting_host").?;

    // Main game module (`src/main.zig`) owns the window, rendering, and input polling.
    const game_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    game_mod.addImport("engine", engine_mod);
    game_mod.addImport("window_sdl3", window_sdl3_mod);
    game_mod.addImport("sdl3_c", sdl3_c_mod);
    game_mod.addImport("toml_format", toml_format_mod);
    game_mod.addImport("scripting_host", scripting_host_mod);

    const exe = b.addExecutable(.{
        .name = "platformer-2d",
        .root_module = game_mod,
    });
    b.installArtifact(exe);

    // Windows resolves SDL3.dll next to the executable; copy the SDK's pinned DLL into `zig-out/bin`.
    if (target.result.os.tag == .windows) {
        if (sdk.builder.lazyDependency("sdl3_win64", .{})) |sdl3| {
            b.getInstallStep().dependOn(&b.addInstallBinFile(sdl3.path("SDL3.dll"), "SDL3.dll").step);
        }
    }

    // Stage game data folders alongside the executable so `zig build dist` is self-contained.
    const install_levels = b.addInstallDirectory(.{ .source_dir = b.path("levels"), .install_dir = .prefix, .install_subdir = "levels" });
    const install_data = b.addInstallDirectory(.{ .source_dir = b.path("data"), .install_dir = .prefix, .install_subdir = "data" });
    const install_scripts = b.addInstallDirectory(.{ .source_dir = b.path("scripts"), .install_dir = .prefix, .install_subdir = "scripts" });
    b.getInstallStep().dependOn(&install_levels.step);
    b.getInstallStep().dependOn(&install_data.step);
    b.getInstallStep().dependOn(&install_scripts.step);
    b.step("dist", "Stage the standalone 2D game distribution in zig-out").dependOn(b.getInstallStep());

    // `zig build run` launches the game window; extra arguments after `--` (e.g. `levels/world2.toml`) pass through.
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step("run", "Play the 2D platformer game").dependOn(&run.step);

    // Quick automated checks: 1 visual frame (`smoke`) and 60 headless ticks (`headless`).
    const smoke = b.addRunArtifact(exe);
    smoke.setCwd(b.path("."));
    smoke.addArg("--smoke");
    b.step("smoke", "Render one 2D frame and exit").dependOn(&smoke.step);

    const headless_run = b.addRunArtifact(exe);
    headless_run.setCwd(b.path("."));
    headless_run.addArgs(&.{ "--headless", "--ticks", "60" });
    b.step("headless", "Run 60 headless simulation ticks without opening a window").dependOn(&headless_run.step);

    // Unit tests run purely headless (no SDL window or GPU needed).
    const loader_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/level_loader.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    loader_tests.root_module.addImport("toml_format", toml_format_mod);

    const sim_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/platformer.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    sim_tests.root_module.addImport("engine", engine_mod);
    sim_tests.root_module.addImport("scripting_host", scripting_host_mod);
    sim_tests.root_module.addImport("toml_format", toml_format_mod);

    const test_step = b.step("test", "Run data loader and headless physics tests");
    test_step.dependOn(&b.addRunArtifact(loader_tests).step);
    test_step.dependOn(&b.addRunArtifact(sim_tests).step);
}
