//! Project scaffolding and the `zengy run` launcher (spawns the `zengy-runtime` executable).

const std = @import("std");
const builtin = @import("builtin");

pub fn writeFileRelative(io: std.Io, path: []const u8, content: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
}

pub fn scaffoldProject(allocator: std.mem.Allocator, io: std.Io, name: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, name);

    const toml_path = try std.fmt.allocPrint(allocator, "{s}/game.toml", .{name});
    defer allocator.free(toml_path);
    const toml_src = try std.fmt.allocPrint(allocator,
        \\[game]
        \\title = "{s}"
        \\width = 1280
        \\height = 720
        \\mode = "headless"
        \\plugins = []
        \\
    , .{name});
    defer allocator.free(toml_src);
    try writeFileRelative(io, toml_path, toml_src);
    std.debug.print("Created minimal project '{s}/'. Add packages explicitly for optional features.\n", .{name});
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
    try argv_list.append(allocator, runtime_path);
    while (args_it.next()) |arg| {
        try argv_list.append(allocator, arg);
    }

    var child = std.process.spawn(io, .{ .argv = argv_list.items }) catch |err| {
        std.debug.print(
            "[zengy] Could not start '{s}': {}. Install zengy-runtime beside the CLI or make it available on PATH.\n",
            .{ runtime_bin, err },
        );
        return err;
    };
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) return error.RuntimeExitedWithError,
        else => return error.RuntimeExitedWithError,
    }
}
