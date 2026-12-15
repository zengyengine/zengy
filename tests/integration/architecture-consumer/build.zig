//! Standalone consumer project build for the A00.4 architecture compatibility fixture.

const std = @import("std");

/// Builds the standalone consumer executable (`run`) and verification suite (`test`).
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const sdk = b.dependency("zengy", .{
        .target = target,
        .optimize = optimize,
        .@"sdk-only" = true,
        .@"zengy-profile" = "headless",
    });
    const arch_pkg = b.dependency("arch_gameplay", .{ .@"source-only" = true });
    const navigation_pkg = b.dependency("arch_navigation", .{});
    var selected: std.StringHashMapUnmanaged(*std.Build.Module) = .empty;
    const arch_mod = @import("arch_gameplay").createZengyModule(b, arch_pkg, sdk, target, optimize, &selected);
    selected.put(b.allocator, "arch_gameplay", arch_mod) catch @panic("out of memory selecting arch_gameplay module");
    const navigation_mod = @import("arch_navigation").createZengyModule(b, navigation_pkg, sdk, target, optimize, &selected);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    exe_mod.addImport("zengy", sdk.module("zengy"));
    exe_mod.addImport("engine", sdk.module("engine"));
    exe_mod.addImport("arch_gameplay", arch_mod);
    exe_mod.addImport("arch_navigation", navigation_mod);

    const exe = b.addExecutable(.{
        .name = "architecture-consumer",
        .root_module = exe_mod,
    });
    const install_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_exe.step);

    const run_cmd = b.addRunArtifact(exe);
    b.step("run", "Run the standalone architecture consumer fixture").dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    test_mod.addImport("zengy", sdk.module("zengy"));
    test_mod.addImport("engine", sdk.module("engine"));
    test_mod.addImport("arch_gameplay", arch_mod);
    test_mod.addImport("arch_navigation", navigation_mod);

    const tests = b.addTest(.{ .root_module = test_mod });
    b.step("test", "Run architecture consumer integration tests").dependOn(&b.addRunArtifact(tests).step);
}
