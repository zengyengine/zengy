//! Project scaffolding and the `zengy run` launcher (spawns the `zengy-runtime` executable).

const std = @import("std");
const builtin = @import("builtin");

pub fn writeFileRelative(io: std.Io, path: []const u8, content: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
}

pub const managed_marker = ".zengy-project";
pub const managed_build =
    \\//! Project build entrypoint. Generated wiring lives in .zengy/generated/.
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    @import(".zengy/generated/packages.zig").build(b);
    \\}
    \\
;

pub fn managedProfile(allocator: std.mem.Allocator, io: std.Io) !?[]const u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, managed_marker, allocator, .limited(128)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(raw);
    const profile = std.mem.trim(u8, raw, " \r\n\t");
    if (std.mem.eql(u8, profile, "headless")) return "headless";
    if (std.mem.eql(u8, profile, "desktop")) return "desktop";
    return error.InvalidManagedProject;
}

pub fn scaffoldProject(allocator: std.mem.Allocator, io: std.Io, name: []const u8, sdk_source: []const u8, template: []const u8) !void {
    if (name.len == 0 or name.len > 64 or !std.ascii.isAlphabetic(name[0])) return error.InvalidProjectName;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidProjectName;
    const profile: []const u8 = if (std.ascii.eqlIgnoreCase(template, "zeng")) "headless" else if (std.ascii.eqlIgnoreCase(template, "edge")) "desktop" else return error.UnknownProjectTemplate;
    if (sdk_source.len == 0) {
        std.debug.print("No SDK source configured. Set ZENGY_SDK_SOURCE to an immutable SDK archive or a local SDK checkout.\n", .{});
        return error.MissingSdkSource;
    }
    const cwd = std.Io.Dir.cwd();
    cwd.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => return error.ProjectAlreadyExists,
        else => return err,
    };
    // Only remove a directory created exclusively by this invocation.
    errdefer cwd.deleteTree(io, name) catch |err| std.debug.print("Could not remove incomplete scaffold: {s}\n", .{@errorName(err)});
    const process = @import("process.zig");
    try process.runArgvIn(allocator, io, &.{ "zig", "init" }, name);
    if (std.mem.startsWith(u8, sdk_source, "https://")) {
        try process.runArgvIn(allocator, io, &.{ "zig", "fetch", "--save-exact=zengy", sdk_source }, name);
    } else {
        try @import("plugin_commands.zig").installEngineDependency(allocator, io, sdk_source, name);
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const generated = try @import("composer.zig").renderGame(alloc);
    const dir = try std.fmt.allocPrint(alloc, "{s}/.zengy/generated", .{name});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/build.zig", .{name}), managed_build);
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/.zengy/generated/packages.zig", .{name}), generated.build);
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/.zengy/generated/composition.zig", .{name}), generated.composition);
    const toml_src = try std.fmt.allocPrint(alloc,
        \\[game]
        \\title = "{s}"
        \\width = 1280
        \\height = 720
        \\mode = "{s}"
        \\plugins = []
        \\
    , .{ name, if (std.mem.eql(u8, profile, "desktop")) "2d" else "headless" });
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/game.toml", .{name}), toml_src);
    const game_source =
        \\//! Game-owned Zig entrypoint. Register modules before the runtime initializes.
        \\const std = @import("std");
        \\const zengy = @import("zengy");
        \\
        \\pub fn register(app: *zengy.App) !void {
        \\    _ = app;
        \\}
        \\
        \\test "game starter" {
        \\    try std.testing.expect(true);
        \\}
        \\
    ;
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/src/game.zig", .{name}), game_source);
    // Remove the unused sources created by zig init in this fresh project.
    for ([_][]const u8{ "src/main.zig", "src/root.zig" }) |unused| {
        const path = try std.fs.path.join(alloc, &.{ name, unused });
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/.gitignore", .{name}), ".zengy/\n.zig-cache/\nzig-pkg/\nzig-out/\ndist/\n");
    const catalog = @import("catalog.zig");
    const initial_lock: catalog.Lock = .{};
    const lock_bytes = try std.json.Stringify.valueAlloc(alloc, initial_lock, .{ .whitespace = .indent_2 });
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ name, catalog.lock_path }), lock_bytes);
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ name, managed_marker }), profile);
    std.debug.print("Created managed project '{s}/' ({s}). Add packages explicitly.\n", .{ name, template });
}

fn copyDesktopLibrary(allocator: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8) !void {
    const library_dir = try std.fs.path.join(allocator, &.{ root, "lib" });
    defer allocator.free(library_dir);
    const cwd = std.Io.Dir.cwd();
    var source = try cwd.openDir(io, library_dir, .{});
    defer source.close(io);
    var output = try cwd.openDir(io, "zig-out/bin", .{});
    defer output.close(io);
    try source.copyFile(name, output, name, io, .{});
}

fn copySiblingLibrary(allocator: std.mem.Allocator, io: std.Io, executable_dir: []const u8, name: []const u8) !void {
    const source = try std.fs.path.join(allocator, &.{ executable_dir, name });
    defer allocator.free(source);
    var output = try std.Io.Dir.cwd().openDir(io, "zig-out/bin", .{});
    defer output.close(io);
    try std.Io.Dir.cwd().copyFile(source, output, name, io, .{});
}

/// Use development libraries from the distributed CLI bundle by default.
/// Source checkouts may explicitly select their own compatible SDK roots.
fn buildDesktop(allocator: std.mem.Allocator, io: std.Io, executable_dir: ?[]const u8, wgpu_override: ?[]const u8, sdl_override: ?[]const u8, step: []const u8, optimize: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const process = @import("process.zig");
    const bundled_wgpu: ?[]const u8 = if (executable_dir) |dir| try std.fs.path.join(a, &.{ dir, "sdk", "wgpu-native" }) else null;
    const bundled_sdl: ?[]const u8 = if (executable_dir) |dir| try std.fs.path.join(a, &.{ dir, "sdk", "sdl3" }) else null;
    const default_wgpu = if (bundled_wgpu) |root| blk: {
        if (process.fileExists(a, io, root, "include/webgpu/webgpu.h")) break :blk root;
        break :blk ".deps/wgpu-native";
    } else ".deps/wgpu-native";
    const wgpu_root = cwd.realPathFileAlloc(io, wgpu_override orelse default_wgpu, a) catch |err| {
        std.debug.print("Desktop SDK missing: install the desktop CLI bundle or set ZENGY_WGPU_ROOT to the pinned wgpu-native SDK.\n", .{});
        return err;
    };
    if (!process.fileExists(a, io, wgpu_root, "include/webgpu/webgpu.h")) return error.MissingDesktopSdk;
    const sdl_root: ?[]const u8 = if (sdl_override) |root| try cwd.realPathFileAlloc(io, root, a) else if (bundled_sdl) |root| blk: {
        if (process.fileExists(a, io, root, "lib")) break :blk root;
        break :blk null;
    } else null;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "zig", "build", step, optimize, "-Dzengy-profile=desktop", try std.fmt.allocPrint(a, "-Dwgpu-root={s}", .{wgpu_root}) });
    if (sdl_root) |root| try argv.appendSlice(a, &.{ "--search-prefix", root });
    try process.runArgv(a, io, argv.items);
    if (!std.mem.eql(u8, step, "runtime")) return;
    const wgpu_name = switch (builtin.os.tag) {
        .windows => "wgpu_native.dll",
        .macos => "libwgpu_native.dylib",
        .linux => "libwgpu_native.so",
        else => return error.UnsupportedDesktopPlatform,
    };
    try copyDesktopLibrary(a, io, wgpu_root, wgpu_name);
    if (sdl_root) |root| {
        const sdl_name = switch (builtin.os.tag) {
            .windows => "SDL3.dll",
            .macos => "libSDL3.0.dylib",
            .linux => "libSDL3.so.0",
            else => unreachable,
        };
        if (builtin.os.tag == .windows) {
            if (executable_dir) |dir| {
                if (process.fileExists(a, io, dir, sdl_name)) {
                    try copySiblingLibrary(a, io, dir, sdl_name);
                } else try copyDesktopLibrary(a, io, root, sdl_name);
            } else try copyDesktopLibrary(a, io, root, sdl_name);
        } else try copyDesktopLibrary(a, io, root, sdl_name);
    }
}

/// Regenerate the managed composition and execute an explicit build step.
pub fn buildManaged(allocator: std.mem.Allocator, io: std.Io, profile: []const u8, step: []const u8, optimize: []const u8, wgpu_override: ?[]const u8, sdl_override: ?[]const u8) !void {
    const process = @import("process.zig");
    if (!process.cwdFileExists(io, "build.zig") or !process.cwdFileExists(io, "build.zig.zon")) return error.ZigProjectRequired;
    try @import("composer.zig").composeLock(allocator, io);
    if (std.mem.eql(u8, step, "runtime")) try @import("install.zig").refreshLocalNative(allocator, io);
    if (std.mem.eql(u8, profile, "desktop")) {
        const executable_dir = std.process.executableDirPathAlloc(io, allocator) catch null;
        defer if (executable_dir) |path| allocator.free(path);
        try buildDesktop(allocator, io, executable_dir, wgpu_override, sdl_override, step, optimize);
    } else {
        try process.runArgv(allocator, io, &.{ "zig", "build", step, optimize, "-Dzengy-profile=headless" });
    }
}

pub fn runProject(allocator: std.mem.Allocator, io: std.Io, args_it: anytype, wgpu_override: ?[]const u8, sdl_override: ?[]const u8) !void {
    const runtime_bin = if (builtin.os.tag == .windows) "zengy-runtime.exe" else "zengy-runtime";
    const executable_dir = std.process.executableDirPathAlloc(io, allocator) catch null;
    defer if (executable_dir) |path| allocator.free(path);
    const sibling_runtime = if (executable_dir) |dir|
        try std.fs.path.join(allocator, &.{ dir, runtime_bin })
    else
        null;
    defer if (sibling_runtime) |path| allocator.free(path);
    const runtime_path = if (sibling_runtime) |path| blk: {
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| break :blk path else |_| {}
        break :blk runtime_bin;
    } else runtime_bin;

    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(allocator);
    // A static provider is compiled in the project, never injected into the distributed runtime.
    // Opt in explicitly; a manifest-only project keeps using the standalone runtime.
    const first_arg = args_it.next();
    const profile = try managedProfile(allocator, io);
    const explicit_runtime = first_arg != null and std.mem.eql(u8, first_arg.?, "--project-runtime");
    if (profile != null or explicit_runtime) {
        if (!@import("process.zig").cwdFileExists(io, "build.zig") or !@import("process.zig").cwdFileExists(io, "build.zig.zon")) {
            std.debug.print("[zengy] --project-runtime requires a Zig project with a run build step.\n", .{});
            return error.ZigProjectRequired;
        }
        if (profile) |p| {
            try buildManaged(allocator, io, p, "runtime", "-Doptimize=ReleaseSafe", wgpu_override, sdl_override);
        } else try @import("process.zig").runArgv(allocator, io, &.{ "zig", "build", "runtime", "-Doptimize=ReleaseSafe" });
        // Run the installed artifact directly; Zig 0.17 no longer exposes b.args.
        try argv_list.append(allocator, if (builtin.os.tag == .windows) "zig-out/bin/zengy-runtime.exe" else "./zig-out/bin/zengy-runtime");
        if (!explicit_runtime) {
            if (first_arg) |arg| try argv_list.append(allocator, arg);
        }
    } else {
        try argv_list.append(allocator, runtime_path);
        if (first_arg) |arg| try argv_list.append(allocator, arg);
    }
    while (args_it.next()) |arg| {
        try argv_list.append(allocator, arg);
    }

    var child = std.process.spawn(io, .{ .argv = argv_list.items }) catch |err| {
        std.debug.print(
            "[zengy] Could not start '{s}': {}. Ensure the selected runtime or Zig toolchain is available.\n",
            .{ argv_list.items[0], err },
        );
        return err;
    };
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.RuntimeExitedWithError,
        else => return error.RuntimeExitedWithError,
    }
}
