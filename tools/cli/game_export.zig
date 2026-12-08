//! Host-platform game distribution. Never copy the SDK, source tree or dependency caches.
const std = @import("std");
const builtin = @import("builtin");
const project = @import("project.zig");
const catalog = @import("catalog.zig");
const process = @import("process.zig");
const toml = @import("toml_format").TomlService;

fn safePath(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or std.fs.path.isAbsolute(path)) return false;
    for (path) |c| if (c < 32 or c == 127 or c == '\\' or c == ':' or c == '"') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.') return false;
        if (std.mem.endsWith(u8, part, ".") or std.mem.endsWith(u8, part, " ")) return false;
    }
    return true;
}

fn safeOutput(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    // Fixed source/build locations must never become an export destination.
    for ([_][]const u8{ "src", "assets", "scripts", "ui", "zig-out", "build", "include", "licenses" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) return false;
    }
    return true;
}

/// Verify each component independently before copying. Do not follow links
/// from the selected project or generated artifact directories.
fn verifyFile(io: std.Io, dir: std.Io.Dir, path: []const u8) anyerror!void {
    if (std.mem.indexOfScalar(u8, path, '/')) |at| {
        const parent = try dir.openDir(io, path[0..at], .{ .follow_symlinks = false });
        defer parent.close(io);
        return verifyFile(io, parent, path[at + 1 ..]);
    }
    const handle = try dir.openFile(io, path, .{ .follow_symlinks = false });
    defer handle.close(io);
    const stat = try handle.stat(io);
    if (stat.kind != .file) return error.ExportUnsupportedFile;
}

fn copyFile(io: std.Io, source: std.Io.Dir, from: []const u8, dest: std.Io.Dir, to: []const u8) !void {
    try verifyFile(io, source, from);
    if (std.fs.path.dirname(to)) |parent| try dest.createDirPath(io, parent);
    try source.copyFile(from, dest, to, io, .{});
}

fn copyContent(a: std.mem.Allocator, io: std.Io, dest: std.Io.Dir, root: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const source = cwd.openDir(io, root, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer source.close(io);
    try dest.createDirPath(io, root);
    const target = try dest.openDir(io, root, .{});
    defer target.close(io);
    var walker = try source.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        // Hidden files, links and special devices are not distribution assets.
        if (!safePath(entry.basename)) return error.ExportUnsupportedContent;
        switch (entry.kind) {
            .directory => try target.createDirPath(io, entry.path),
            .file => {
                const handle = try entry.dir.openFile(io, entry.basename, .{ .follow_symlinks = false });
                handle.close(io);
                try entry.dir.copyFile(entry.basename, target, entry.path, io, .{});
            },
            else => return error.ExportUnsupportedContent,
        }
    }
}

fn copyNative(a: std.mem.Allocator, io: std.Io, dest: std.Io.Dir, entry: catalog.LockEntry) !void {
    const revision = if (entry.local_path != null) "local" else entry.commit;
    const cwd = std.Io.Dir.cwd();
    const root = try std.fmt.allocPrint(a, ".zengy/plugins/{s}/{s}", .{ entry.name, revision });
    const receipt = try std.fmt.allocPrint(a, "{s}/entry.txt", .{root});
    try verifyFile(io, cwd, receipt);
    const bytes = try cwd.readFileAlloc(io, receipt, a, .limited(1024));
    const value = std.mem.trim(u8, bytes, " \r\n\t");
    const at = std.mem.indexOfScalar(u8, value, '/') orelse return error.InvalidPluginEntry;
    if (!std.mem.eql(u8, revision, value[0..at])) return error.InvalidPluginEntry;
    const library = value[at + 1 ..];
    if (!safePath(library) or std.mem.indexOfScalar(u8, library, '/') != null or !@import("install.zig").isPluginLib(library)) return error.InvalidPluginEntry;
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, library });
    try copyFile(io, cwd, receipt, dest, receipt);
    try copyFile(io, cwd, path, dest, path);
}

pub fn dispatch(init: std.process.Init, args: anytype) !void {
    const a = init.gpa;
    const io = init.io;
    const profile = (try project.managedProfile(a, io)) orelse return error.ManagedProjectRequired;
    var output: []const u8 = "dist";
    if (args.next()) |flag| {
        if (!std.mem.eql(u8, flag, "--output")) return error.InvalidExportArguments;
        output = args.next() orelse return error.MissingExportOutput;
        if (args.next() != null) return error.InvalidExportArguments;
    }
    if (!safeOutput(output)) return error.InvalidExportOutput;
    const cwd = std.Io.Dir.cwd();
    if (process.cwdFileExists(io, output)) return error.ExportDestinationExists;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bytes = try cwd.readFileAlloc(io, "game.toml", alloc, .limited(4 * 1024 * 1024));
    const manifest = try toml.parseGameManifest(alloc, bytes);
    // Initial export handles managed composition only. Explicit unmanaged
    // plugins may carry external dependencies or absolute paths.
    if (manifest.plugins.len != 0) return error.ExportExplicitPluginsUnsupported;
    for ([_][]const u8{ manifest.entry_script, manifest.ui }) |path| {
        if (path.len == 0) continue;
        if (!safePath(path)) return error.InvalidExportContentPath;
        try verifyFile(io, cwd, path);
    }
    if (std.mem.eql(u8, profile, "headless") and !std.mem.eql(u8, manifest.mode, "headless")) return error.ExportProfileMismatch;
    // Desktop distribution must prove relocatable loaders on each target before
    // being advertised. Headless exports can include managed native plugins.
    if (!std.mem.eql(u8, profile, "headless")) return error.DesktopExportNotYetSupported;
    const lock = try catalog.readLock(alloc, io);
    try project.buildManaged(a, io, profile, "runtime", "-Doptimize=ReleaseSafe", init.environ_map.get("ZENGY_WGPU_ROOT"), init.environ_map.get("ZENGY_SDL3_ROOT"));
    try cwd.createDir(io, output, .default_dir);
    errdefer cwd.deleteTree(io, output) catch {};
    const dest = try cwd.openDir(io, output, .{ .follow_symlinks = false });
    defer dest.close(io);
    const binary = if (builtin.os.tag == .windows) "zengy-runtime.exe" else "zengy-runtime";
    const binary_path = try std.fmt.allocPrint(alloc, "zig-out/bin/{s}", .{binary});
    try copyFile(io, cwd, binary_path, dest, binary);
    try copyFile(io, cwd, "game.toml", dest, "game.toml");
    for ([_][]const u8{ "assets", "scripts", "ui", "licenses" }) |root| try copyContent(alloc, io, dest, root);
    for ([_][]const u8{ manifest.entry_script, manifest.ui }) |path| {
        if (path.len != 0) try copyFile(io, cwd, path, dest, path);
    }
    for (lock.packages) |entry| {
        if (entry.kind == .native_plugin) try copyNative(alloc, io, dest, entry);
    }
    const readme = try dest.createFile(io, "RUN.txt", .{ .exclusive = true });
    defer readme.close(io);
    try readme.writeStreamingAll(io, if (builtin.os.tag == .windows)
        "Open a terminal in this folder and run zengy-runtime.exe --ticks 60. Zig and the Zengy CLI are not required.\n"
    else
        "Open a terminal in this folder and run ./zengy-runtime --ticks 60. Zig and the Zengy CLI are not required.\n");
    std.debug.print("Exported host-platform headless game to {s}/. Run from that directory.\n", .{output});
}
