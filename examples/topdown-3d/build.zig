// Build script for the 3D Top-Down Survival game example (`examples/topdown-3d`).
// Demonstrates a modular game layout:
// - `src/sim/*`: pure headless ECS modules (survival, inventory, crafting, AI, TOML/JSON loaders).
// - `src/main.zig`: desktop client shell connecting `zengy.bootstrap` 3D rendering, camera, and input.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wgpu_root = b.option([]const u8, "wgpu-root", "Path to the pinned wgpu-native SDK") orelse "../../.deps/wgpu-native";

    // Pull the Zengy SDK in `desktop` profile so 3D rendering (`gpu_3d`, `camera`, `wgpu`) is enabled.
    const sdk = b.dependency("zengy", .{
        .target = target,
        .optimize = optimize,
        .@"sdk-only" = true,
        .@"zengy-profile" = "desktop",
        .@"wgpu-root" = wgpu_root,
    });
    const zengy_mod = sdk.module("zengy");
    const engine_mod = sdk.module("engine");
    const window_mod = zengy_mod.import_table.get("window").?;
    const graphics_mod = zengy_mod.import_table.get("graphics").?;
    const draw_2d_mod = zengy_mod.import_table.get("draw_2d").?;
    const ui_core_mod = zengy_mod.import_table.get("ui_core").?;
    const ui_widgets_mod = zengy_mod.import_table.get("ui_widgets").?;
    const ui_plume_mod = zengy_mod.import_table.get("ui_plume").?;
    const toml_format_mod = zengy_mod.import_table.get("toml_format").?;
    const scripting_host_mod = zengy_mod.import_table.get("scripting_host").?;

    // Main game executable module.
    const game_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    game_mod.addImport("zengy", zengy_mod);
    game_mod.addImport("engine", engine_mod);
    game_mod.addImport("window", window_mod);
    game_mod.addImport("window_sdl3", zengy_mod.import_table.get("window_sdl3").?);
    game_mod.addImport("graphics", graphics_mod);
    game_mod.addImport("draw_2d", draw_2d_mod);
    game_mod.addImport("ui_core", ui_core_mod);
    game_mod.addImport("ui_widgets", ui_widgets_mod);
    game_mod.addImport("ui_plume", ui_plume_mod);
    game_mod.addImport("gpu_3d", zengy_mod.import_table.get("gpu_3d").?);
    game_mod.addImport("camera", zengy_mod.import_table.get("camera").?);
    game_mod.addImport("render_3d", zengy_mod.import_table.get("render_3d").?);
    game_mod.addImport("toml_format", toml_format_mod);
    game_mod.addImport("scripting_host", scripting_host_mod);

    if (target.result.os.tag == .linux) game_mod.addRPathSpecial("$ORIGIN");
    if (target.result.os.tag == .macos) game_mod.addRPathSpecial("@loader_path");

    const exe = b.addExecutable(.{
        .name = "topdown-3d",
        .root_module = game_mod,
    });
    b.installArtifact(exe);

    if (target.result.os.tag == .windows) {
        if (sdk.builder.lazyDependency("sdl3_win64", .{})) |sdl3| {
            b.getInstallStep().dependOn(&b.addInstallBinFile(sdl3.path("SDL3.dll"), "SDL3.dll").step);
        }
    }

    // Stage external data & script folders alongside the executable for standalone distribution.
    const install_data = b.addInstallDirectory(.{ .source_dir = b.path("data"), .install_dir = .prefix, .install_subdir = "data" });
    const install_scripts = b.addInstallDirectory(.{ .source_dir = b.path("scripts"), .install_dir = .prefix, .install_subdir = "scripts" });
    b.getInstallStep().dependOn(&install_data.step);
    b.getInstallStep().dependOn(&install_scripts.step);
    b.step("dist", "Stage the standalone 3D top-down game distribution in zig-out").dependOn(b.getInstallStep());

    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step("run", "Play the 3D top-down survival game").dependOn(&run.step);

    const smoke = b.addRunArtifact(exe);
    smoke.setCwd(b.path("."));
    smoke.addArg("--smoke");
    b.step("smoke", "Render one 3D frame and exit").dependOn(&smoke.step);

    const headless_run = b.addRunArtifact(exe);
    headless_run.setCwd(b.path("."));
    headless_run.addArgs(&.{ "--headless", "--ticks", "120" });
    b.step("headless", "Run 120 headless simulation ticks without opening a window").dependOn(&headless_run.step);

    // Pure headless unit tests for each `src/sim/` module (no window or GPU needed).
    const test_step = b.step("test", "Run headless data-loader, survival, inventory, and world tests");

    const loader_tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("src/sim/data_loader.zig"), .target = target, .optimize = optimize }),
    });
    loader_tests.root_module.addImport("toml_format", toml_format_mod);
    test_step.dependOn(&b.addRunArtifact(loader_tests).step);

    const survival_tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("src/sim/survival.zig"), .target = target, .optimize = optimize }),
    });
    survival_tests.root_module.addImport("engine", engine_mod);
    test_step.dependOn(&b.addRunArtifact(survival_tests).step);

    const inventory_tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("src/sim/inventory.zig"), .target = target, .optimize = optimize }),
    });
    inventory_tests.root_module.addImport("engine", engine_mod);
    inventory_tests.root_module.addImport("toml_format", toml_format_mod);
    test_step.dependOn(&b.addRunArtifact(inventory_tests).step);

    const world_tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("src/sim/world.zig"), .target = target, .optimize = optimize }),
    });
    world_tests.root_module.addImport("engine", engine_mod);
    world_tests.root_module.addImport("scripting_host", scripting_host_mod);
    world_tests.root_module.addImport("toml_format", toml_format_mod);
    test_step.dependOn(&b.addRunArtifact(world_tests).step);

    const hud_ui_tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize }),
    });
    hud_ui_tests.root_module.addImport("engine", engine_mod);
    hud_ui_tests.root_module.addImport("window", window_mod);
    hud_ui_tests.root_module.addImport("graphics", graphics_mod);
    hud_ui_tests.root_module.addImport("draw_2d", draw_2d_mod);
    hud_ui_tests.root_module.addImport("ui_core", ui_core_mod);
    hud_ui_tests.root_module.addImport("ui_widgets", ui_widgets_mod);
    hud_ui_tests.root_module.addImport("ui_plume", ui_plume_mod);
    hud_ui_tests.root_module.addImport("toml_format", toml_format_mod);
    test_step.dependOn(&b.addRunArtifact(hud_ui_tests).step);
}
