//! Developer benchmarks and performance workloads.

const std = @import("std");
const Modules = @import("modules.zig").Modules;

/// Adds benchmark targets.
pub fn add(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mods: Modules) void {
    const engine_mod = mods.engine_mod;
    const graphics_mod = mods.graphics_mod;
    const ui_core_mod = mods.ui_core_mod;
    const scene_mod = mods.scene_mod;
    const json_format_mod = mods.json_format_mod;
    const assets_mod = mods.assets_mod;

    // Microbenchmark suite (`benchmarks/main.zig`)
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("benchmarks/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bench_mod.addImport("engine", engine_mod);
    bench_mod.addImport("graphics", graphics_mod);
    bench_mod.addImport("ui_core", ui_core_mod);
    bench_mod.addImport("scene", scene_mod);
    bench_mod.addImport("json_format", json_format_mod);
    bench_mod.addImport("assets", assets_mod);
    bench_mod.addImport("animation", mods.animation_mod);
    bench_mod.addImport("prism", mods.prism_mod);
    bench_mod.addImport("prefab", mods.prefab_mod);

    const bench_exe = b.addExecutable(.{
        .name = "zengy-bench",
        .root_module = bench_mod,
    });
    b.installArtifact(bench_exe);
    const run_bench = b.addRunArtifact(bench_exe);
    // `zig build run-bench -Dbench-quick=true` runs the suite with the smaller sizes of the A10 sections (21-27).
    if (b.option(bool, "bench-quick", "Run the benchmark suite with smaller sizes in sections 21-25") orelse false) {
        run_bench.addArg("--quick");
    }
    const run_bench_step = b.step("run-bench", "Run the engine microbenchmark suite");
    run_bench_step.dependOn(&run_bench.step);

    const ui_bindings_test_mod = b.createModule(.{
        .root_source_file = b.path("benchmarks/ui_bindings.zig"),
        .target = target,
        .optimize = optimize,
    });
    ui_bindings_test_mod.addImport("ui_core", ui_core_mod);
    const ui_bindings_test = b.addTest(.{ .root_module = ui_bindings_test_mod });
    const ui_bindings_test_step = b.step("test-bench-ui-bindings", "Test the reactive UI binding benchmark workload");
    ui_bindings_test_step.dependOn(&b.addRunArtifact(ui_bindings_test).step);

    const filtered_query_test_mod = b.createModule(.{
        .root_source_file = b.path("benchmarks/ecs_filtered_query.zig"),
        .target = target,
        .optimize = optimize,
    });
    filtered_query_test_mod.addImport("engine", engine_mod);
    const filtered_query_test = b.addTest(.{ .root_module = filtered_query_test_mod });
    const filtered_query_test_step = b.step("test-bench-ecs-filtered-query", "Test the wide filtered ECS query benchmark workload");
    filtered_query_test_step.dependOn(&b.addRunArtifact(filtered_query_test).step);

    const hook_churn_test_mod = b.createModule(.{
        .root_source_file = b.path("benchmarks/component_hook_churn.zig"),
        .target = target,
        .optimize = optimize,
    });
    hook_churn_test_mod.addImport("engine", engine_mod);
    const hook_churn_test = b.addTest(.{ .root_module = hook_churn_test_mod });
    const hook_churn_test_step = b.step("test-bench-component-hook-churn", "Test the component lifecycle hook churn benchmark workload");
    hook_churn_test_step.dependOn(&b.addRunArtifact(hook_churn_test).step);
}
