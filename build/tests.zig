//! Test suites: per-module unit, integration and C ABI tests behind the `test` step.

const std = @import("std");
const Modules = @import("modules.zig").Modules;
const Integrations = @import("official_integrations.zig").Integrations;

/// Registers every test root. `examples` supplies the C plugin install and capture check steps.
pub fn add(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mods: Modules, examples: @import("examples.zig").Result, integrations: ?Integrations) void {
    const engine_mod = mods.engine_mod;
    const zengy_mod = mods.zengy_mod;
    const bootstrap_runtime_mod = mods.bootstrap_runtime_mod;
    const c_abi_mod = mods.c_abi_mod;
    const window_mod = mods.window_mod;
    const graphics_mod = mods.graphics_mod;
    const ui_core_mod = mods.ui_core_mod;
    const ui_widgets_mod = mods.ui_widgets_mod;
    const ui_plume_mod = mods.ui_plume_mod;
    const scripting_host_mod = mods.scripting_host_mod;
    const assets_mod = mods.assets_mod;
    const scene_mod = mods.scene_mod;
    const testing_sdk_mod = mods.testing_sdk_mod;
    const prefab_mod = mods.prefab_mod;
    const physics_mod = mods.physics_mod;
    const animation_mod = mods.animation_mod;
    const json_format_mod = mods.json_format_mod;
    const toml_format_mod = mods.toml_format_mod;
    const file_watcher_mod = mods.file_watcher_mod;
    const input_mod = mods.input_mod;
    const input_haptics_mod = mods.input_haptics_mod;
    const camera_mod = mods.camera_mod;
    const state_mod = mods.state_mod;
    const audio_mod = mods.audio_mod;
    const render_3d_mod = mods.render_3d_mod;
    const gizmos_mod = mods.gizmos_mod;
    const shapes_mod = mods.shapes_mod;
    const dev_tools_mod = mods.dev_tools_mod;
    const observability_mod = mods.observability_mod;
    const picking_mod = mods.picking_mod;
    const log_mod = mods.log_mod;
    const zaudio_pkg_mod = mods.zaudio_pkg_mod;
    const audio_zaudio_mod = mods.audio_zaudio_mod;
    const audio_decode_mod = mods.audio_decode_mod;
    const text_mod = mods.text_mod;
    const render_2d_mod = mods.render_2d_mod;
    const prism_mod = mods.prism_mod;
    const helios_mod = mods.helios_mod;

    // Official package compatibility runs only through this dedicated target. It is never part of `test`,
    // so the SDK suite does not fetch or compile optional packages or repeat the internal suite per platform.
    const official_step = b.step("test-official-integrations", "Official package compatibility tests (requires -Dofficial-integrations=true)");
    if (integrations == null) {
        official_step.dependOn(&b.addFail("test-official-integrations requires -Dofficial-integrations=true; official packages are not fetched by default").step);
    }

    // Per-module test suites
    const test_step = b.step("test", "Run all per-module unit, integration, and C ABI tests");
    const core_tests_step = b.step("test-core", "Core ECS and scheduler");
    test_step.dependOn(core_tests_step);
    const runtime_tests_step = b.step("test-runtime", "Runtime path and hook helpers");
    test_step.dependOn(runtime_tests_step);
    const physics_tests_step = b.step("test-physics", "Physics contracts and provider fixtures");
    test_step.dependOn(physics_tests_step);
    const ui_tests_step = b.step("test-ui", "UI core and widgets");
    test_step.dependOn(ui_tests_step);
    const rendering_tests_step = b.step("test-rendering", "CPU rendering contracts");
    test_step.dependOn(rendering_tests_step);
    const animation_tests_step = b.step("test-animation", "Animation");
    test_step.dependOn(animation_tests_step);
    const audio_tests_step = b.step("test-audio", "Audio");
    test_step.dependOn(audio_tests_step);
    const assets_tests_step = b.step("test-assets", "Assets and scenes");
    test_step.dependOn(assets_tests_step);
    const abi_tests_step = b.step("test-abi", "Native ABI");
    test_step.dependOn(abi_tests_step);
    const platform_tests_step = b.step("test-platform", "Platform and input");
    test_step.dependOn(platform_tests_step);
    const scripting_tests_step = b.step("test-scripting", "Scripting host");
    test_step.dependOn(scripting_tests_step);
    const serialization_tests_step = b.step("test-serialization", "Serialization");
    test_step.dependOn(serialization_tests_step);
    for (examples.plugin_example_test_steps) |example_tests| abi_tests_step.dependOn(example_tests);
    // Headless UI examples that use ui_markup need the official package and belong to the official target.
    if (examples.ui_examples_test_step) |step| official_step.dependOn(step);
    // Headless navigation village smoke (Navigation + Character + UI-free runtime composition with assertions).
    if (examples.village_smoke_step) |step| official_step.dependOn(step);

    const sdk_tests = b.addTest(.{ .root_module = zengy_mod });
    test_step.dependOn(&b.addRunArtifact(sdk_tests).step);
    const bootstrap_tests = b.addTest(.{ .root_module = bootstrap_runtime_mod });
    test_step.dependOn(&b.addRunArtifact(bootstrap_tests).step);

    const addModuleTest = struct {
        fn add(
            builder: *std.Build,
            step: *std.Build.Step,
            path: anytype,
            tgt: std.Build.ResolvedTarget,
            opt: std.builtin.OptimizeMode,
            link_c: bool,
            imports: []const struct { name: []const u8, mod: *std.Build.Module },
            dep_step: ?*std.Build.Step,
        ) void {
            const m = builder.createModule(.{
                .root_source_file = if (@TypeOf(path) == std.Build.LazyPath) path else builder.path(path),
                .target = tgt,
                .optimize = opt,
                .link_libc = link_c,
            });
            for (imports) |imp| {
                m.addImport(imp.name, imp.mod);
            }
            const t = builder.addTest(.{ .root_module = m });
            const r = builder.addRunArtifact(t);
            if (dep_step) |ds| r.step.dependOn(ds);
            step.dependOn(&r.step);
        }
    }.add;

    const plugin_path_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/runtimes/zengy-runtime/src/plugin_paths.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    runtime_tests_step.dependOn(&b.addRunArtifact(plugin_path_tests).step);

    const platformer_tests_step = b.step("test-platformer-2d", "Run headless tests for the 2D platformer game example");
    addModuleTest(b, platformer_tests_step, "examples/platformer-2d/src/level_loader.zig", target, optimize, false, &.{
        .{ .name = "toml_format", .mod = mods.toml_format_mod },
    }, null);
    addModuleTest(b, platformer_tests_step, "examples/platformer-2d/src/platformer.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scripting_host", .mod = scripting_host_mod },
        .{ .name = "toml_format", .mod = mods.toml_format_mod },
    }, null);
    core_tests_step.dependOn(platformer_tests_step);

    const topdown_tests_step = b.step("test-topdown-3d", "Run headless tests for the 3D top-down survival game example");
    addModuleTest(b, topdown_tests_step, "examples/topdown-3d/src/sim/data_loader.zig", target, optimize, false, &.{
        .{ .name = "toml_format", .mod = mods.toml_format_mod },
    }, null);
    addModuleTest(b, topdown_tests_step, "examples/topdown-3d/src/sim/survival.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, topdown_tests_step, "examples/topdown-3d/src/sim/inventory.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "toml_format", .mod = mods.toml_format_mod },
    }, null);
    addModuleTest(b, topdown_tests_step, "examples/topdown-3d/src/sim/world.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scripting_host", .mod = scripting_host_mod },
        .{ .name = "toml_format", .mod = mods.toml_format_mod },
    }, null);
    addModuleTest(b, topdown_tests_step, "examples/topdown-3d/src/tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "draw_2d", .mod = mods.draw_2d_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
        .{ .name = "ui_widgets", .mod = ui_widgets_mod },
        .{ .name = "ui_plume", .mod = ui_plume_mod },
        .{ .name = "toml_format", .mod = mods.toml_format_mod },
    }, null);
    core_tests_step.dependOn(topdown_tests_step);

    addModuleTest(b, test_step, "tools/docgen/main.zig", target, optimize, false, &.{}, null);

    // The render regression suite needs a GPU and a window, so it joins `zig build test` only on request.
    const capture_in_test = b.option(bool, "capture", "Also run the GPU render regression suite (capture-check) as part of `zig build test`") orelse false;
    if (capture_in_test) test_step.dependOn(examples.capture_check_step);

    const hook_tracker_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/runtimes/zengy-runtime/src/hook_tracker.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    runtime_tests_step.dependOn(&b.addRunArtifact(hook_tracker_tests).step);

    addModuleTest(b, core_tests_step, "src/core/tests/core_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/curves.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, core_tests_step, "src/core/spatial.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, animation_tests_step, "src/core/tests/animation_tests.zig", target, optimize, false, &.{.{ .name = "engine", .mod = engine_mod }}, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
        .{ .name = "animation", .mod = mods.animation_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_state_machine_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
        .{ .name = "animation", .mod = animation_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_graph_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_graph_animator_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_graph_format_tests.zig", target, optimize, false, &.{
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_graph_blend_space_2d_tests.zig", target, optimize, false, &.{
        .{ .name = "animation", .mod = animation_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_graph_layer_tests.zig", target, optimize, false, &.{
        .{ .name = "animation", .mod = animation_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_graph_root_motion_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_audit_tests.zig", target, optimize, false, &.{
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_playback_audit_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
        .{ .name = "animation", .mod = animation_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_blend_from_rest_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
        .{ .name = "animation", .mod = animation_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_correctness_audit_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_second_audit_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_module_audit_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    if (integrations) |ext| {
        addModuleTest(b, official_step, ext.character_dep.path("tests/character_tests.zig"), target, optimize, false, &.{
            .{ .name = "engine", .mod = engine_mod },
            .{ .name = "scene", .mod = scene_mod },
            .{ .name = "animation", .mod = animation_mod },
            .{ .name = "character", .mod = ext.character_mod },
        }, null);

        const navigation_tests = b.addTest(.{ .root_module = ext.navigation_test_mod });
        official_step.dependOn(&b.addRunArtifact(navigation_tests).step);
    }
    addModuleTest(b, core_tests_step, "src/core/tests/core_audit_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/world_batch_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/system_failure_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/observers_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/world_evolution_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/entity_disabling_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/relationships_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/tasks_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/scheduler_plugin_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/reflection_native_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/system_params_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/messages_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/release_06_core_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/run_conditions_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/relationship_contract_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    // Relation ids, the snapshot's full edge copy, and the cascade and reject target despawn policies (A03.1).
    addModuleTest(b, core_tests_step, "src/core/tests/relationship_policy_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/entity_clone_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/introspection_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/schedule_inspect_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/schedule/registry.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, core_tests_step, "src/core/schedule/plan.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, core_tests_step, "src/core/tests/schedule_registry_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/sub_app_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/sub_app_lease_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, core_tests_step, "src/core/tests/system_params_diagnostics_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    // The typed-systems example is a test root too, so its assertions run with the core suite.
    addModuleTest(b, core_tests_step, "examples/typed-systems/main.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    // The headless-ecs example (A02) is a test root: the typed movement system must match the raw one.
    addModuleTest(b, core_tests_step, "examples/headless-ecs/main.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    // The sub-app example is a test root as well: a manual preview child runs headless with the core suite.
    addModuleTest(b, core_tests_step, "examples/sub-app/main.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    // The custom-schedules example (A04) is a test root: a plugin's manual schedule and its teardown run headless.
    addModuleTest(b, core_tests_step, "examples/custom-schedules/main.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    // The relationships example (A03.4) is a test root: custom relations, a subtree clone and stale handles run headless.
    addModuleTest(b, core_tests_step, "examples/relationships/main.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    // Compile-fail contracts: each case must be rejected with its diagnostic. A case that compiles,
    // or fails with a different message, fails this step. The build runner matches a diagnostic line
    // by its end, so each expected text is the suffix of the message that identifies the case.
    const compile_fail_cases = [_]struct { file: []const u8, expected: []const u8 }{
        .{ .file = "unsupported_param.zig", .expected = "use Res, ResMut, OptionalRes, Query, Commands or *SystemContext" },
        .{ .file = "custom_without_contract.zig", .expected = "use Res, ResMut, OptionalRes, Query, Commands or *SystemContext" },
        .{ .file = "duplicate_write.zig", .expected = "conflicting access to resource:duplicate_write.Score" },
        .{ .file = "read_then_write.zig", .expected = "conflicting access to resource:read_then_write.Score" },
        .{ .file = "write_then_read.zig", .expected = "conflicting access to resource:write_then_read.Score" },
        .{ .file = "reader_and_writer.zig", .expected = "conflicting access to resource:core.messages.Messages(reader_and_writer.Hit)" },
        .{ .file = "bad_return.zig", .expected = "must return void or an error union, found u32" },
        .{ .file = "overaligned_local.zig", .expected = "exceeds the 16-byte limit" },
        .{ .file = "invalid_callback.zig", .expected = "typed system must be a function, found comptime_int" },
        .{ .file = "group_conflict.zig", .expected = "conflicting access to resource:group_conflict.Score" },
        .{ .file = "group_pointer_member.zig", .expected = "must be a value parameter, not a pointer" },
        .{ .file = "relationship_empty_id.zig", .expected = "relationship id must not be empty" },
        .{ .file = "relationship_long_id.zig", .expected = "relationship id is longer than 128 bytes" },
    };
    for (compile_fail_cases) |case| {
        const case_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/core/tests/compile_fail/{s}", .{case.file})),
            .target = target,
            .optimize = optimize,
        });
        case_mod.addImport("engine", engine_mod);
        const case_test = b.addTest(.{ .root_module = case_mod });
        case_test.expect_errors = .{ .contains = case.expected };
        core_tests_step.dependOn(&case_test.step);
    }
    const arch_gameplay_fixture_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration/architecture-consumer/package/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    arch_gameplay_fixture_mod.addImport("engine", engine_mod);
    const arch_navigation_fixture_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration/architecture-consumer/navigation/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    arch_navigation_fixture_mod.addImport("engine", engine_mod);
    arch_navigation_fixture_mod.addImport("arch_gameplay", arch_gameplay_fixture_mod);
    addModuleTest(b, core_tests_step, "tests/integration/architecture-consumer/src/main.zig", target, optimize, false, &.{
        .{ .name = "zengy", .mod = zengy_mod },
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "arch_gameplay", .mod = arch_gameplay_fixture_mod },
        .{ .name = "arch_navigation", .mod = arch_navigation_fixture_mod },
    }, null);
    // Headless architecture-village reference project (A10.4): one game-shaped acceptance scenario over the 0.4 APIs.
    addModuleTest(b, core_tests_step, "tests/projects/architecture-village/main.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "prism", .mod = prism_mod },
    }, null);
    // Keep the desktop-profile SDK-facade smoke test separate from the headless
    // suite so it can compile without initializing native GPU/window code.
    if (mods.desktop_profile) {
        const edge_village_step = b.step("test-architecture-village-edge", "Compile and run the package-free Edge village smoke test");
        addModuleTest(b, edge_village_step, "tests/projects/architecture-village/edge.zig", target, optimize, false, &.{
            .{ .name = "zengy", .mod = zengy_mod },
        }, null);
    }

    addModuleTest(b, abi_tests_step, "src/core/tests/abi_tests.zig", target, optimize, true, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "c_abi", .mod = c_abi_mod },
    }, &examples.install_c_plugin.step);

    addModuleTest(b, platform_tests_step, "src/platform/window/tests/window_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
    }, null);

    // Backend-neutral GPU contract: handle pools, command recorder and format helpers.
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/gpu.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/frame.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/extension_resources.zig", target, optimize, false, &.{}, null);
    // Zig only collects tests from the root module, so files that live inside `graphics` need their own roots here.
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/image_decode.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/image_encode.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/block_codec.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/basis.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/texture_data.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/tests/texture_processor_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "graphics", .mod = graphics_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/tests/texture_stream_tests.zig", target, optimize, false, &.{
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "graphics", .mod = graphics_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/screenshot.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gpu/tests/graphics_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
    }, null);

    addModuleTest(b, ui_tests_step, "src/ui/tests/ui_core_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
        .{ .name = "text", .mod = text_mod },
    }, null);
    addModuleTest(b, ui_tests_step, "src/ui/tests/ui_framework_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
    }, null);
    addModuleTest(b, ui_tests_step, "src/ui/tests/ui_integration_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
    }, null);
    const composition_bridge_mod = b.createModule(.{
        .root_source_file = b.path("src/ui/composition_bridge.zig"),
        .target = target,
        .optimize = optimize,
    });
    composition_bridge_mod.addImport("engine", engine_mod);
    composition_bridge_mod.addImport("graphics", graphics_mod);
    composition_bridge_mod.addImport("scene", scene_mod);
    composition_bridge_mod.addImport("ui_core", ui_core_mod);
    addModuleTest(b, ui_tests_step, "src/ui/tests/composition_bridge_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
        .{ .name = "composition_bridge", .mod = composition_bridge_mod },
    }, null);
    addModuleTest(b, ui_tests_step, "src/ui/tests/ui_composition_facade_tests.zig", target, optimize, false, &.{
        .{ .name = "zengy", .mod = zengy_mod },
    }, null);
    // Headless consumer examples (A08.4 and A09.1). Each is a test root, so its assertions run with its suite.
    addModuleTest(b, animation_tests_step, "examples/animation-graph/main.zig", target, optimize, false, &.{
        .{ .name = "animation", .mod = animation_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, ui_tests_step, "examples/ui-composition/main.zig", target, optimize, false, &.{
        .{ .name = "zengy", .mod = zengy_mod },
    }, null);

    if (integrations) |ext| {
        addModuleTest(b, official_step, ext.markup_dep.path("tests/ui_frontends_tests.zig"), target, optimize, false, &.{
            .{ .name = "ui_core", .mod = ui_core_mod },
            .{ .name = "ui_markup", .mod = ext.ui_markup_mod },
        }, null);
    }

    addModuleTest(b, ui_tests_step, "src/ui/widgets/tests/ui_widgets_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
        .{ .name = "ui_widgets", .mod = ui_widgets_mod },
    }, null);

    addModuleTest(b, ui_tests_step, "src/ui/plume/tests/ui_plume_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
        .{ .name = "ui_widgets", .mod = ui_widgets_mod },
        .{ .name = "ui_plume", .mod = ui_plume_mod },
        .{ .name = "testing_sdk", .mod = testing_sdk_mod },
    }, null);

    addModuleTest(b, ui_tests_step, "src/ui/plume/tests/plume_regression_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
        .{ .name = "ui_widgets", .mod = ui_widgets_mod },
        .{ .name = "ui_plume", .mod = ui_plume_mod },
    }, null);
    addModuleTest(b, ui_tests_step, "src/ui/plume/tests/plume_style_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
        .{ .name = "ui_widgets", .mod = ui_widgets_mod },
        .{ .name = "ui_plume", .mod = ui_plume_mod },
    }, null);
    addModuleTest(b, ui_tests_step, "src/ui/plume/tests/plume_controls_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
        .{ .name = "ui_widgets", .mod = ui_widgets_mod },
        .{ .name = "ui_plume", .mod = ui_plume_mod },
    }, null);

    addModuleTest(b, scripting_tests_step, "src/scripting/tests/scripting_host_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scripting_host", .mod = scripting_host_mod },
    }, null);
    addModuleTest(b, scripting_tests_step, "src/scripting/tests/script_api_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scripting_host", .mod = scripting_host_mod },
    }, null);
    addModuleTest(b, scripting_tests_step, "src/scripting/tests/script_reflect_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scripting_host", .mod = scripting_host_mod },
    }, null);
    addModuleTest(b, scripting_tests_step, "src/scripting/tests/script_refs_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scripting_host", .mod = scripting_host_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, scripting_tests_step, "src/scripting/tests/script_catalog_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scripting_host", .mod = scripting_host_mod },
    }, null);

    addModuleTest(b, assets_tests_step, "src/assets/tests/assets_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/assets/tests/asset_reference_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/assets/tests/asset_lifecycle_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/assets/tests/asset_binding_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/assets/tests/asset_entity_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/assets/tests/asset_hot_reload_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/assets/tests/asset_request_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/assets/tests/asset_template_format_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/assets/tests/asset_cook_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/assets/tests/asset_template_request_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    // The asset-templates example (A05) is a test root: instancing, the cooked round trip and per-slot diagnostics run headless.
    addModuleTest(b, assets_tests_step, "examples/asset-templates/main.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);

    addModuleTest(b, assets_tests_step, "src/scene/prefab/tests/prefab_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "prefab", .mod = prefab_mod },
        .{ .name = "toml_format", .mod = toml_format_mod },
    }, null);
    // A03.4 prefab hierarchy: ChildOf links, cleanup, clone and external references without the TOML/JSON parsers.
    addModuleTest(b, assets_tests_step, "src/scene/prefab/tests/prefab_hierarchy_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "prefab", .mod = prefab_mod },
        .{ .name = "scene", .mod = scene_mod },
    }, null);

    addModuleTest(b, assets_tests_step, "src/scene/tests/scene_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/scene/tests/ready_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/scene/tests/composition_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/scene/tests/zsn_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/scene/tests/composition_load_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    // A06.5 reload (`reload.zig`) and the `.zsn` asset loader (`zsn_loader.zig`).
    addModuleTest(b, assets_tests_step, "src/scene/tests/composition_loader_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/scene/tests/composition_reload_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/scene/tests/composition_auto_reload_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    // The scene-composition example (A06.6) is a test root: the builder and its ZSN text share one fingerprint,
    // and the scene instances, patches and undoes headless with the composition suite.
    addModuleTest(b, assets_tests_step, "examples/scene-composition/main.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    // A10.2 fault injection and invariant roots: one block, so the A10.2 wiring is reviewed together.
    addModuleTest(b, core_tests_step, "src/core/tests/fault_injection_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, assets_tests_step, "src/scene/tests/scene_fault_injection_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
    }, null);
    addModuleTest(b, animation_tests_step, "src/animation/tests/animation_graph_fault_tests.zig", target, optimize, false, &.{
        .{ .name = "animation", .mod = animation_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/tests/render_3d_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "camera", .mod = camera_mod },
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "prism", .mod = prism_mod },
        .{ .name = "render_3d", .mod = render_3d_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/tests/gltf_import_audit_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "render_3d", .mod = render_3d_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/tests/gltf_morph_weights_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "render_3d", .mod = render_3d_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/tests/gltf_morph_targets_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "camera", .mod = camera_mod },
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "render_3d", .mod = render_3d_mod },
    }, null);

    // In-file tests of render_3d.zig (extraction, shadow-caster routing, glTF spawn helpers).
    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/render_3d.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "camera", .mod = camera_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "animation", .mod = animation_mod },
    }, null);

    // In-file glTF parser and asset-loader tests (accessors, sparse data, primitives, cooked meshes)
    // are not reached through the `render_3d` module import above either.
    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/gltf.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/gltf_asset_loader.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "animation", .mod = animation_mod },
    }, null);

    // Unit tests inside render_3d files are not reached through the `render_3d` module import above.
    for ([_][]const u8{
        "src/renderer/render_3d/brdf_math.zig",
        "src/renderer/render_3d/ibl.zig",
        "src/renderer/render_3d/cluster.zig",
    }) |path| addModuleTest(b, rendering_tests_step, path, target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);

    // Has no dependencies, so its in-file test runs with the file as root.
    addModuleTest(b, rendering_tests_step, "src/renderer/gizmos/stroke_font.zig", target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/gizmos/tests/gizmos_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "camera", .mod = camera_mod },
        .{ .name = "gizmos", .mod = gizmos_mod },
        .{ .name = "scene", .mod = mods.scene_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/shaders.zig", target, optimize, false, &.{
        .{ .name = "assets", .mod = assets_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/wesl_library.zig", target, optimize, false, &.{}, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/materials.zig", target, optimize, false, &.{}, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/gpu_culling.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/culling_contracts.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/geometry/tests/shapes_tests.zig", target, optimize, false, &.{
        .{ .name = "shapes", .mod = shapes_mod },
    }, null);

    addModuleTest(b, test_step, "src/diagnostics/frame_stats.zig", target, optimize, false, &.{}, null);

    addModuleTest(b, test_step, "src/diagnostics/tests/dev_tools_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "dev_tools", .mod = dev_tools_mod },
    }, null);

    // The observability example is a test root as well.
    addModuleTest(b, test_step, "examples/observability/main.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "observability", .mod = observability_mod },
    }, null);
    addModuleTest(b, test_step, "src/diagnostics/tests/observability_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "dev_tools", .mod = dev_tools_mod },
        .{ .name = "assets", .mod = assets_mod },
        .{ .name = "observability", .mod = observability_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/interaction/picking/tests/picking_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "input", .mod = input_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "camera", .mod = camera_mod },
        .{ .name = "render_3d", .mod = render_3d_mod },
        .{ .name = "picking", .mod = picking_mod },
    }, null);

    if (integrations) |ext| {
        addModuleTest(b, official_step, ext.remote_dep.path("tests/remote_tests.zig"), target, optimize, false, &.{
            .{ .name = "engine", .mod = engine_mod },
            .{ .name = "window", .mod = window_mod },
            .{ .name = "graphics", .mod = graphics_mod },
            .{ .name = "ui_core", .mod = ui_core_mod },
            .{ .name = "dev_tools", .mod = dev_tools_mod },
            .{ .name = "picking", .mod = picking_mod },
            .{ .name = "log", .mod = log_mod },
            .{ .name = "remote", .mod = ext.remote_mod },
        }, null);
    }

    addModuleTest(b, test_step, "src/diagnostics/logging/tests/log_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "log", .mod = log_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/prism/tests/prism_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "prism", .mod = prism_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/prism/tests/render_extract_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "prism", .mod = prism_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/prism/tests/render_extract_schedule_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "prism", .mod = prism_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/prism/tests/render_pass_graph_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "prism", .mod = prism_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/prism/tests/render_extension_hooks_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "prism", .mod = prism_mod },
        .{ .name = "graphics", .mod = graphics_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/prism/tests/render_extension_graph_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "prism", .mod = prism_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "render_3d", .mod = render_3d_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/material_layout.zig", target, optimize, false, &.{}, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/helios/tests/helios_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "prism", .mod = prism_mod },
        .{ .name = "helios", .mod = helios_mod },
    }, null);
    addModuleTest(b, serialization_tests_step, "src/serialization/toml/tests/toml_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "toml_format", .mod = toml_format_mod },
    }, null);

    addModuleTest(b, serialization_tests_step, "src/serialization/persistence.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
    }, null);

    addModuleTest(b, serialization_tests_step, "src/serialization/user_settings.zig", target, optimize, false, &.{}, null);

    addModuleTest(b, physics_tests_step, "src/navigation/navigation.zig", target, optimize, false, &.{}, null);

    addModuleTest(b, serialization_tests_step, "src/serialization/json/tests/json_tests.zig", target, optimize, true, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "json_format", .mod = json_format_mod },
    }, null);

    addModuleTest(b, platform_tests_step, "src/platform/filesystem/tests/file_watcher_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "file_watcher", .mod = file_watcher_mod },
    }, null);

    addModuleTest(b, test_step, "src/testing/tests/testing_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "ui_core", .mod = ui_core_mod },
        .{ .name = "testing_sdk", .mod = testing_sdk_mod },
    }, null);

    if (integrations) |ext| {
        addModuleTest(b, official_step, ext.python_dep.path("tests/scripting_python_tests.zig"), target, optimize, true, &.{
            .{ .name = "engine", .mod = engine_mod },
            .{ .name = "scripting_host", .mod = scripting_host_mod },
            .{ .name = "scripting_python", .mod = ext.scripting_python_mod },
        }, null);
    }

    // Pure-logic parts of the PBR renderer (no GPU needed).
    for ([_][]const u8{
        "src/renderer/render_3d/gpu/pbr/volumetric_lights.zig",
        "src/renderer/render_3d/gpu/pbr/shadow_cull.zig",
        "src/renderer/render_3d/gpu/pbr/shadow_plan.zig",
        "src/renderer/render_3d/gpu/pbr/screen_transport.zig",
    }) |path| addModuleTest(b, rendering_tests_step, path, target, optimize, false, &.{}, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/gpu/pbr/gpu_timing.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "graphics", .mod = graphics_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/testing/render_regression.zig", target, optimize, false, &.{
        .{ .name = "graphics", .mod = graphics_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/text/tests/text_tests.zig", target, optimize, false, &.{
        .{ .name = "text", .mod = text_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/text/var_font.zig", target, optimize, false, &.{}, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/render_2d/draw_2d.zig", target, optimize, true, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "text", .mod = text_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/render_3d/gpu/gpu_3d.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "gizmos", .mod = gizmos_mod },
        .{ .name = "render_3d", .mod = render_3d_mod },
        .{ .name = "dev_tools", .mod = dev_tools_mod },
        .{ .name = "prism", .mod = prism_mod },
    }, null);
    addModuleTest(b, rendering_tests_step, "src/renderer/render_2d/tests/render_2d_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "camera", .mod = camera_mod },
        .{ .name = "render_2d", .mod = render_2d_mod },
    }, null);

    addModuleTest(b, physics_tests_step, "src/physics/tests/physics_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "physics", .mod = physics_mod },
    }, null);

    const physics_sdk_mod = b.createModule(.{
        .root_source_file = b.path("sdk/physics/zig/physics_sdk.zig"),
        .target = target,
        .optimize = optimize,
    });
    physics_sdk_mod.addImport("engine", engine_mod);
    physics_sdk_mod.addImport("physics", physics_mod);

    const physics_conformance_mod = b.createModule(.{
        .root_source_file = b.path("sdk/physics/conformance/conformance.zig"),
        .target = target,
        .optimize = optimize,
    });
    physics_conformance_mod.addImport("engine", engine_mod);
    physics_conformance_mod.addImport("physics", physics_mod);

    const physics_native_template_mod = b.createModule(.{
        .root_source_file = b.path("sdk/physics/templates/native-backend/native_backend.zig"),
        .target = target,
        .optimize = optimize,
    });
    physics_native_template_mod.addImport("engine", engine_mod);
    physics_native_template_mod.addImport("physics", physics_mod);

    const translate_physics_c = b.addTranslateC(.{
        .root_source_file = b.path("include/zengy_physics.h"),
        .target = target,
        .optimize = optimize,
    });
    const c_physics_abi_mod = translate_physics_c.createModule();

    addModuleTest(b, physics_tests_step, "examples/physics/acceptance_plugins.zig", target, optimize, true, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "physics", .mod = physics_mod },
        .{ .name = "physics_sdk", .mod = physics_sdk_mod },
        .{ .name = "physics_conformance", .mod = physics_conformance_mod },
        .{ .name = "physics_native_template", .mod = physics_native_template_mod },
        .{ .name = "c_physics_abi", .mod = c_physics_abi_mod },
    }, examples.install_c_physics_plugins);

    addModuleTest(b, physics_tests_step, "examples/physics/benchmarks.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "physics", .mod = physics_mod },
    }, null);

    addModuleTest(b, rendering_tests_step, "src/renderer/camera/tests/camera_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "graphics", .mod = graphics_mod },
        .{ .name = "input", .mod = input_mod },
        .{ .name = "scene", .mod = scene_mod },
        .{ .name = "camera", .mod = camera_mod },
    }, null);

    addModuleTest(b, platform_tests_step, "src/platform/input/tests/input_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "window", .mod = window_mod },
        .{ .name = "input", .mod = input_mod },
    }, null);

    addModuleTest(b, platform_tests_step, "src/platform/input/haptics/tests/haptics_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "input_haptics", .mod = input_haptics_mod },
    }, null);

    // Linux AT-SPI bridge. Skipped when the ATK headers are not installed so a headless
    // `zig build test` still runs. Core never imports this adapter.
    if (target.result.os.tag == .linux) {
        const a11y_mod = b.createModule(.{
            .root_source_file = b.path("src/platform/accessibility/atk_linux.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        const atk_includes = [_][]const u8{
            "/usr/include/atk-1.0",
            "/usr/include/glib-2.0",
            "/usr/lib/x86_64-linux-gnu/glib-2.0/include",
            "/usr/include/at-spi2-atk/2.0",
            "/usr/include/at-spi-2.0",
            "/usr/include/dbus-1.0",
            "/usr/lib/x86_64-linux-gnu/dbus-1.0/include",
        };
        for (atk_includes) |include| a11y_mod.addIncludePath(.{ .cwd_relative = include });
        a11y_mod.addCSourceFile(.{ .file = b.path("src/platform/accessibility/atk_linux.c"), .flags = &.{"-std=c11"} });
        a11y_mod.addCSourceFile(.{ .file = b.path("src/platform/accessibility/atk_client.c"), .flags = &.{"-std=c11"} });
        a11y_mod.linkSystemLibrary("atk-1.0", .{});
        a11y_mod.linkSystemLibrary("atk-bridge-2.0", .{});
        a11y_mod.linkSystemLibrary("atspi", .{});
        a11y_mod.linkSystemLibrary("gobject-2.0", .{});
        a11y_mod.linkSystemLibrary("glib-2.0", .{});
        a11y_mod.linkSystemLibrary("X11", .{});
        const a11y_test_mod = b.createModule(.{
            .root_source_file = b.path("src/platform/accessibility/tests/atk_linux_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        a11y_test_mod.addImport("ui_core", ui_core_mod);
        a11y_test_mod.addImport("ui_widgets", ui_widgets_mod);
        a11y_test_mod.addImport("a11y_linux", a11y_mod);
        const a11y_tests = b.addTest(.{ .root_module = a11y_test_mod });
        platform_tests_step.dependOn(&b.addRunArtifact(a11y_tests).step);
    }
    // Windows UI Automation bridge. Core never imports this adapter.
    if (target.result.os.tag == .windows) {
        const uia_mod = b.createModule(.{
            .root_source_file = b.path("src/platform/accessibility/uia_windows.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        uia_mod.addCSourceFile(.{ .file = b.path("src/platform/accessibility/uia_windows.c"), .flags = &.{"-std=c11"} });
        uia_mod.linkSystemLibrary("uiautomationcore", .{});
        uia_mod.linkSystemLibrary("ole32", .{});
        uia_mod.linkSystemLibrary("oleaut32", .{});
        uia_mod.linkSystemLibrary("user32", .{});
        const uia_test_mod = b.createModule(.{
            .root_source_file = b.path("src/platform/accessibility/tests/uia_windows_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        uia_test_mod.addImport("a11y_windows", uia_mod);
        const uia_tests = b.addTest(.{ .root_module = uia_test_mod });
        platform_tests_step.dependOn(&b.addRunArtifact(uia_tests).step);
    }
    addModuleTest(b, core_tests_step, "src/core/state/tests/state_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "state", .mod = state_mod },
    }, null);
    addModuleTest(b, audio_tests_step, "src/audio/tests/audio_tests.zig", target, optimize, false, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "audio", .mod = audio_mod },
    }, null);
    const audio_fixtures_mod = b.createModule(.{
        .root_source_file = b.path("src/audio/tests/decode_fixtures.zig"),
        .target = target,
        .optimize = optimize,
    });
    addModuleTest(b, audio_tests_step, "src/audio/backends/zaudio/tests/zaudio_tests.zig", target, optimize, true, &.{
        .{ .name = "engine", .mod = engine_mod },
        .{ .name = "audio", .mod = audio_mod },
        .{ .name = "zaudio", .mod = zaudio_pkg_mod },
        .{ .name = "audio_zaudio", .mod = audio_zaudio_mod },
    }, null);
    addModuleTest(b, audio_tests_step, "src/audio/tests/decode_tests.zig", target, optimize, true, &.{
        .{ .name = "audio_decode", .mod = audio_decode_mod },
    }, null);

    // The fixtures are wired only for tests, so consumers of these modules never see them.
    audio_zaudio_mod.addImport("decode_fixtures", audio_fixtures_mod);
    mods.audio_sdl3_mod.addImport("decode_fixtures", audio_fixtures_mod);
    audio_tests_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = audio_zaudio_mod })).step);

    // SDL3 provider tests. They need the SDL3 library but no display, sound card or controller, so they
    // stay out of the headless `test` step.
    const sdl3_tests_step = b.step("test-sdl3", "SDL3 window, input and audio providers on SDL's dummy drivers");
    for ([_]struct { name: []const u8, mod: *std.Build.Module }{
        .{ .name = "window-sdl3-tests", .mod = mods.window_sdl3_mod },
        .{ .name = "input-sdl3-tests", .mod = mods.input_sdl3_mod },
        .{ .name = "audio-sdl3-tests", .mod = mods.audio_sdl3_mod },
    }) |suite| {
        const suite_tests = b.addTest(.{ .name = suite.name, .root_module = suite.mod });
        if (target.result.os.tag != .windows) {
            sdl3_tests_step.dependOn(&b.addRunArtifact(suite_tests).step);
            continue;
        }
        // The Windows loader needs SDL3.dll beside the executable, so run an installed copy.
        const run = b.addSystemCommand(&.{b.fmt("zig-out/bin/{s}.exe", .{suite.name})});
        run.setCwd(b.path("."));
        run.step.dependOn(&b.addInstallArtifact(suite_tests, .{}).step);
        if (b.lazyDependency("sdl3_win64", .{})) |sdl3| {
            run.step.dependOn(&b.addInstallBinFile(sdl3.path("SDL3.dll"), "SDL3.dll").step);
        }
        sdl3_tests_step.dependOn(&run.step);
    }
}
