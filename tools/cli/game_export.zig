//! Host headless distribution. Copy only runtime files and selected game content.
const std = @import("std");
const builtin = @import("builtin");
const project = @import("project.zig");
const catalog = @import("catalog.zig");
const manifest_parser = @import("toml_format").TomlService;

fn safePath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    for (path) |c| if (c < 32 or c == 127 or c == '\\' or c == ':') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn contentPath(path: []const u8) bool {
    return path.len == 0 or (safePath(path) and
        (std.mem.startsWith(u8, path, "assets/") or std.mem.startsWith(u8, path, "scripts/")));
}

fn copyFile(io: std.Io, source: std.Io.Dir, dest: std.Io.Dir, name: []const u8) !void {
    // Refuse symbolic links and special files. CopyFile preserves executable mode.
    const handle = try source.openFile(io, name, .{ .follow_symlinks = false });
    defer handle.close(io);
    if ((try handle.stat(io)).kind != .file) return error.UnsupportedExportFile;
    try source.copyFile(name, dest, name, io, .{});
}

fn copyTree(io: std.Io, source: std.Io.Dir, dest: std.Io.Dir, depth: usize) !void {
    if (depth > 64) return error.ExportTreeTooDeep;
    var iter = source.iterate();
    while (try iter.next(io)) |entry| {
        switch (entry.kind) {
            .file => try copyFile(io, source, dest, entry.name),
            .directory => {
                const child = try source.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io);
                try dest.createDir(io, entry.name, .default_dir);
                const target = try dest.openDir(io, entry.name, .{ .follow_symlinks = false });
                defer target.close(io);
                try copyTree(io, child, target, depth + 1);
            },
            else => return error.UnsupportedExportFile,
        }
    }
}

fn copyContent(io: std.Io, source: std.Io.Dir, dest: std.Io.Dir, name: []const u8) !void {
    const dir = source.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    try dest.createDir(io, name, .default_dir);
    const target = try dest.openDir(io, name, .{ .follow_symlinks = false });
    defer target.close(io);
    try copyTree(io, dir, target, 0);
}

pub fn dispatch(init: std.process.Init, args: anytype) !void {
    if (args.next() != null) return error.InvalidExportArguments;
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;
    const profile = (try project.managedProfile(a, io)) orelse return error.ManagedGameRequired;
    if (!std.mem.eql(u8, profile, "headless")) {
        std.debug.print("Desktop export requires platform library and license staging; this initial exporter supports the host headless profile only.\n", .{});
        return error.DesktopExportUnavailable;
    }
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, "game.toml", a, .limited(1024 * 1024));
    const manifest = try manifest_parser.parseGameManifest(a, bytes);
    if (!std.mem.eql(u8, manifest.mode, "headless")) return error.ExportProfileMismatch;
    if (!contentPath(manifest.entry_script) or !contentPath(manifest.ui)) return error.ExportContentOutsideAssets;
    if (manifest.plugins.len != 0) return error.ExplicitPluginExportUnsupported;
    const lock = try catalog.readLock(a, io);
    // Native libraries need dependency/receipt staging and loader verification.
    // Fail closed rather than produce a bundle that silently omits a provider.
    for (lock.packages) |entry| if (entry.kind == .native_plugin) return error.NativeExportUnavailable;
    try cwd.createDir(io, "dist", .default_dir);
    errdefer cwd.deleteTree(io, "dist") catch {};
    const dest = try cwd.openDir(io, "dist", .{ .follow_symlinks = false });
    defer dest.close(io);
    try project.buildManaged(a, io, profile, "runtime", "-Doptimize=ReleaseSafe", null, null);
    const out = try cwd.openDir(io, "zig-out/bin", .{ .follow_symlinks = false });
    defer out.close(io);
    const binary = if (builtin.os.tag == .windows) "zengy-runtime.exe" else "zengy-runtime";
    try copyFile(io, out, dest, binary);
    try copyFile(io, cwd, dest, "game.toml");
    try copyContent(io, cwd, dest, "assets");
    try copyContent(io, cwd, dest, "scripts");
    for ([_][]const u8{ manifest.entry_script, manifest.ui }) |path| {
        if (path.len != 0) try dest.access(io, path, .{});
    }
    std.debug.print("Exported host headless game to dist/{s}. Run from dist; Zig and the CLI are not required on the player machine.\n", .{binary});
}
