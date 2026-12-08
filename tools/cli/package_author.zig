//! Scaffold independently distributable packages using the existing composer contract.
const std = @import("std");
const project = @import("project.zig");
const process = @import("process.zig");
const commands = @import("plugin_commands.zig");
const catalog = @import("catalog.zig");

const Kind = enum { static, native, @"ui-frontend" };
const static_build =
    \\const std = @import("std");
    \\const dependencies = @import("src/zengy_dependencies.zig");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    if (b.option(bool, "source-only", "Use the consumer SDK") orelse false) return;
    \\    const target = b.standardTargetOptions(.{});
    \\    // zengy:install-hooks
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const sdk = b.dependency("zengy", .{ .target = target, .optimize = optimize, .@"sdk-only" = true, .@"zengy-profile" = "headless" });
    \\    const module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    \\    module.addImport("zengy", sdk.module("zengy"));
    \\    module.addImport("engine", sdk.module("engine"));
    \\    var selected = dependencies.select(b, sdk, target, optimize);
    \\    defer selected.deinit(b.allocator);
    \\    dependencies.wire(module, &selected);
    \\    const tests = b.addTest(.{ .root_module = module });
    \\    b.getInstallStep().dependOn(&tests.step);
    \\    b.step("check", "Compile package tests").dependOn(&tests.step);
    \\    b.step("test", "Run package tests").dependOn(&b.addRunArtifact(tests).step);
    \\}
    \\
    \\pub fn createZengyModule(b: *std.Build, package: *std.Build.Dependency, sdk: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, selected: *const std.StringHashMapUnmanaged(*std.Build.Module)) *std.Build.Module {
    \\    const module = b.createModule(.{ .root_source_file = package.path("src/root.zig"), .target = target, .optimize = optimize });
    \\    module.addImport("zengy", sdk.module("zengy"));
    \\    module.addImport("engine", sdk.module("engine"));
    \\    dependencies.wire(module, selected);
    \\    return module;
    \\}
    \\
;
const native_build =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    // zengy:install-hooks
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const sdk = b.dependency("zengy", .{ .target = target, .optimize = optimize, .@"sdk-only" = true, .@"zengy-profile" = "headless" });
    \\    const module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    \\    module.addIncludePath(sdk.path("include"));
    \\    module.addCSourceFile(.{ .file = b.path("src/plugin.c"), .flags = &.{"-std=c11"} });
    \\    const lib = b.addLibrary(.{ .name = "zengy_native_plugin", .linkage = .dynamic, .root_module = module });
    \\    b.installArtifact(lib);
    \\    const test_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    \\    test_module.addIncludePath(sdk.path("include"));
    \\    test_module.addCSourceFile(.{ .file = b.path("src/plugin_test.c"), .flags = &.{"-std=c11"} });
    \\    test_module.addCSourceFile(.{ .file = b.path("src/plugin.c"), .flags = &.{"-std=c11"} });
    \\    const test_exe = b.addExecutable(.{ .name = "plugin-test", .root_module = test_module });
    \\    b.step("check", "Compile plugin and tests").dependOn(&lib.step);
    \\    b.step("test", "Run ABI tests").dependOn(&b.addRunArtifact(test_exe).step);
    \\}
    \\
;
const native_test =
    \\#include "engine_extension.h"
    \\int main(void) {
    \\    const AEPluginApi *api = ae_plugin_entry();
    \\    if (!api || api->struct_size < sizeof(AEPluginApi) || api->abi_major != AE_ABI_MAJOR) return 1;
    \\    return 0;
    \\}
    \\
;

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] < 'a' or name[0] > 'z') return false;
    for (name) |c| if (!(c >= 'a' and c <= 'z') and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

fn write(allocator: std.mem.Allocator, io: std.Io, root: []const u8, file: []const u8, bytes: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, file });
    defer allocator.free(path);
    const handle = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    defer handle.close(io);
    try handle.writeStreamingAll(io, bytes);
}

fn scaffold(allocator: std.mem.Allocator, io: std.Io, name: []const u8, kind: Kind, sdk_source: []const u8) !void {
    if (!validName(name)) return error.InvalidPackageName;
    if (sdk_source.len == 0) return error.MissingSdkSource;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sdk_version = (try catalog.readLock(a, io)).sdk_version;
    const module = try std.fmt.allocPrint(a, "pkg_{s}", .{name});
    for (module) |*c| if (c.* == '-') {
        c.* = '_';
    };
    const metadata = if (kind == .static)
        try std.fmt.allocPrint(a, "name = \"{s}\"\nversion = \"0.1.0\"\nengine = \"{s}\"\n[integration]\nregistration = \"static\"\nmodule = \"{s}\"\nentry = \"module\"\n", .{ name, sdk_version, module })
    else if (kind == .@"ui-frontend")
        try std.fmt.allocPrint(a, "name = \"{s}\"\nversion = \"0.1.0\"\nengine = \"{s}\"\n[integration]\nregistration = \"ui-frontend\"\nmodule = \"{s}\"\nentry = \"loadUi\"\nformat = \"{s}\"\n", .{ name, sdk_version, module, name })
    else
        try std.fmt.allocPrint(a, "name = \"{s}\"\nversion = \"0.1.0\"\nengine = \"{s}\"\n[integration]\nregistration = \"native\"\n", .{ name, sdk_version });
    _ = try @import("pkg_manifest.zig").parse(a, metadata);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, name, .default_dir);
    errdefer cwd.deleteTree(io, name) catch |err| std.debug.print("Could not remove incomplete package scaffold: {s}\n", .{@errorName(err)});
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ name, "src" }));
    try write(a, io, name, "zengy.toml", metadata);
    try write(a, io, name, "build.zig.zon", try commands.renderManagedBuildZon(a, name));
    try write(a, io, name, ".gitignore", ".zig-cache/\nzig-pkg/\nzig-out/\n.zengy/\n");
    if (kind == .static) {
        const source = try std.fmt.allocPrint(a,
            \\const std = @import("std");
            \\const engine = @import("engine");
            \\
            \\fn register(raw: *anyopaque) !void {{
            \\    _ = raw;
            \\    std.debug.print("Package registered: {s}\\n", .{{}});
            \\}}
            \\
            \\pub fn module() engine.Module {{
            \\    return .{{ .descriptor = .{{ .id = "{s}", .version = "0.1.0" }}, .build = register }};
            \\}}
            \\
            \\test "module identity" {{
            \\    try std.testing.expectEqualStrings("{s}", module().descriptor.id);
            \\}}
            \\
        , .{ name, name, name });
        try write(a, io, name, "src/root.zig", source);
        try write(a, io, name, "build.zig", static_build);
    } else if (kind == .@"ui-frontend") {
        const source =
            \\//! Minimal plaintext frontend. Replace this parser with your own document format.
            \\const std = @import("std");
            \\const zengy = @import("zengy");
            \\const UiTree = zengy.ui.core.UiTree;
            \\
            \\pub fn loadUi(allocator: std.mem.Allocator, input: []const u8, tree: *UiTree) !void {
            \\    _ = allocator;
            \\    const text = std.mem.trim(u8, input, " \\r\\n\\t");
            \\    if (text.len == 0) return error.EmptyUiDocument;
            \\    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
            \\    _ = try tree.createNode(null, .{ .id = "frontend-root", .kind = .label, .text = text });
            \\}
            \\
            \\test "frontend creates an owned UI label" {
            \\    var tree = UiTree.init(std.testing.allocator);
            \\    defer tree.deinit();
            \\    var document = [_]u8{ 'H', 'i' };
            \\    try loadUi(std.testing.allocator, &document, &tree);
            \\    document[0] = 'X';
            \\    try std.testing.expectEqual(@as(usize, 1), tree.roots.items.len);
            \\    try std.testing.expectEqualStrings("Hi", tree.nodes.items[tree.roots.items[0]].text);
            \\    try std.testing.expectError(error.EmptyUiDocument, loadUi(std.testing.allocator, " ", &tree));
            \\}
            \\
        ;
        try write(a, io, name, "src/root.zig", source);
        try write(a, io, name, "build.zig", static_build);
        try write(a, io, name, "README.md", "Custom UI frontend. Install into a managed game, set ui_format to this package's format and use the UI document field in the SDK game manifest. The starter renders plaintext as a label. Run zengy test before extending the parser.\n");
    } else {
        const source = try std.fmt.allocPrint(a,
            \\#include "engine_extension.h"
            \\#include <stdio.h>
            \\static AEStatus load(const AEHostApi *host, void **state) {{
            \\    if (!host || !state || host->struct_size < sizeof(AEHostApi) || host->abi_major != AE_ABI_MAJOR) return AE_UNSUPPORTED_ABI;
            \\    *state = NULL;
            \\    return AE_OK;
            \\}}
            \\static AEStatus start(void *state) {{ (void)state; fputs("Native package started: {s}\\n", stderr); return AE_OK; }}
            \\static void stop(void *state) {{ (void)state; }}
            \\static void unload(void *state) {{ (void)state; }}
            \\static const AEPluginApi api = {{
            \\    sizeof(AEPluginApi), AE_ABI_MAJOR, AE_ABI_MINOR, {{ "{s}", {d} }}, load, start, stop, unload
            \\}};
            \\const AEPluginApi *ae_plugin_entry(void) {{ return &api; }}
            \\
        , .{ name, name, name.len });
        try write(a, io, name, "src/plugin.c", source);
        try write(a, io, name, "src/plugin_test.c", native_test);
        try write(a, io, name, "build.zig", native_build);
    }
    try write(a, io, name, "src/zengy_dependencies.zig", try @import("package_dependencies.zig").render(a, .{}));
    try write(a, io, name, "zengy.lock.json", try std.json.Stringify.valueAlloc(a, @as(catalog.Lock, .{}), .{ .whitespace = .indent_2 }));
    if (std.mem.startsWith(u8, sdk_source, "https://")) {
        try process.runArgvIn(a, io, &.{ "zig", "fetch", "--save-exact=zengy", sdk_source }, name);
    } else try commands.installEngineDependency(a, io, sdk_source, name);
    std.debug.print("Created managed package '{s}' ({s}). Test with zengy test; install it into a managed game with zengy add ../{s}.\n", .{ name, @tagName(kind), name });
}

pub fn dispatch(init: std.process.Init, args: anytype) !void {
    const action = args.next() orelse return error.MissingPackageAction;
    if (std.mem.eql(u8, action, "pack") or std.mem.eql(u8, action, "publish")) {
        try @import("package_distribution.zig").dispatch(init, args, action);
        return;
    }
    if (!std.mem.eql(u8, action, "new")) return error.UnknownPackageAction;
    const name = args.next() orelse return error.MissingPackageName;
    var kind: Kind = .static;
    var kind_seen = false;
    var with_ai = false;
    while (args.next()) |flag| {
        if (std.mem.eql(u8, flag, "--ai")) {
            if (with_ai) return error.DuplicatePackageOption;
            with_ai = true;
        } else if (std.mem.eql(u8, flag, "--kind")) {
            if (kind_seen) return error.DuplicatePackageOption;
            kind_seen = true;
            const value = args.next() orelse return error.MissingPackageKind;
            kind = std.meta.stringToEnum(Kind, value) orelse return error.UnknownPackageKind;
        } else return error.UnknownPackageOption;
    }
    const sdk_source = init.environ_map.get("ZENGY_SDK_SOURCE") orelse @import("cli_config").sdk_source;
    try scaffold(init.gpa, init.io, name, kind, sdk_source);
    if (with_ai) try @import("ai_toolkit.zig").installAt(init.gpa, init.io, name);
}
