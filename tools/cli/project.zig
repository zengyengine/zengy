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
    if (std.Io.Dir.cwd().access(io, name, .{})) |_| return error.ProjectAlreadyExists else |err| {
        if (err != error.FileNotFound) return err;
    }
    try std.Io.Dir.cwd().createDirPath(io, name);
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
    const generated = try @import("composer.zig").render(alloc, &.{});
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
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/.gitignore", .{name}), ".zengy/\n.zig-cache/\nzig-out/\n");
    try writeFileRelative(io, try std.fmt.allocPrint(alloc, "{s}/{s}", .{ name, managed_marker }), profile);
    std.debug.print("Created managed project '{s}/' ({s}). Add packages explicitly.\n", .{ name, template });
}

pub fn runProject(allocator: std.mem.Allocator, io: std.Io, args_it: anytype) !void {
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
        if (profile != null) {
            try @import("composer.zig").composeLock(allocator, io);
            try @import("install.zig").refreshLocalNative(allocator, io);
        }
        if (!@import("process.zig").cwdFileExists(io, "build.zig") or !@import("process.zig").cwdFileExists(io, "build.zig.zon")) {
            std.debug.print("[zengy] --project-runtime requires a Zig project with a run build step.\n", .{});
            return error.ZigProjectRequired;
        }
        if (profile) |p| {
            const flag = try std.fmt.allocPrint(allocator, "-Dzengy-profile={s}", .{p});
            defer allocator.free(flag);
            try @import("process.zig").runArgv(allocator, io, &.{ "zig", "build", "runtime", "-Doptimize=ReleaseSafe", flag });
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
