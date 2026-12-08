//! Conservative host distribution and source archives. Never publish implicitly.
const std = @import("std");
const builtin = @import("builtin");
const project = @import("project.zig");
const process = @import("process.zig");
const catalog = @import("catalog.zig");
const operation = @import("project_operation.zig");

fn safeRelative(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    for (path) |c| if (c < 32 or c == 127 or c == '\\' or c == ':') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or part[0] == '.') return false;
    }
    return true;
}

fn copyRegular(io: std.Io, source: std.Io.Dir, name: []const u8, dest: std.Io.Dir, target: []const u8) !void {
    const file = try source.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.UnsupportedExportFile;
    try source.copyFile(name, dest, target, io, .{});
}

fn copyFolder(a: std.mem.Allocator, io: std.Io, dest: std.Io.Dir, name: []const u8) !void {
    const source = std.Io.Dir.cwd().openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer source.close(io);
    try dest.createDir(io, name, .default_dir);
    const output = try dest.openDir(io, name, .{ .follow_symlinks = false });
    defer output.close(io);
    var walker = try source.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        // Source tree is user-controlled; refuse links, hidden and nonregular files.
        const normalized = try a.dupe(u8, entry.path);
        defer a.free(normalized);
        for (normalized) |*c| if (c.* == '\\') { c.* = '/'; };
        if (!safeRelative(normalized)) return error.UnsupportedExportFile;
        switch (entry.kind) {
            .directory => try output.createDirPath(io, entry.path),
            .file => try copyRegular(io, entry.dir, entry.basename, output, entry.path),
            else => return error.UnsupportedExportFile,
        }
    }
}

pub fn exportGame(init: std.process.Init, args: anytype) !void {
    if (args.next() != null) return error.InvalidExportArguments;
    const a = init.gpa;
    const io = init.io;
    const profile = (try project.managedProfile(a, io)) orelse return error.ManagedGameRequired;
    if (!std.mem.eql(u8, profile, "headless")) return error.DesktopExportNotYetSupported;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const lock = try catalog.readLock(alloc, io);
    for (lock.packages) |entry| if (entry.kind == .native_plugin) return error.NativeExportNotYetSupported;
    const bytes = try cwd.readFileAlloc(io, "game.toml", alloc, .limited(1024 * 1024));
    const manifest = try @import("toml_format").TomlService.parseGameManifest(alloc, bytes);
    if (!std.mem.eql(u8, manifest.mode, "headless") or manifest.plugins.len != 0) return error.UnsupportedExportManifest;
    for ([_][]const u8{ manifest.entry_script, manifest.ui }) |path| {
        if (path.len == 0) continue;
        if (!safeRelative(path)) return error.UnsupportedExportFile;
        if (!std.mem.startsWith(u8, path, "assets/") and !std.mem.startsWith(u8, path, "scripts/")) return error.ExportContentOutsideSupportedFolders;
        try cwd.access(io, path, .{});
    }
    // A new output directory is reserved exclusively; never replace a previous export.
    try cwd.createDir(io, "dist", .default_dir);
    errdefer cwd.deleteTree(io, "dist") catch {};
    try project.buildManaged(a, io, profile, "runtime", "-Doptimize=ReleaseSafe", null, null);
    const dest = try cwd.openDir(io, "dist", .{ .follow_symlinks = false });
    defer dest.close(io);
    const bin = try cwd.openDir(io, "zig-out/bin", .{ .follow_symlinks = false });
    defer bin.close(io);
    const runtime = if (builtin.os.tag == .windows) "zengy-runtime.exe" else "zengy-runtime";
    try copyRegular(io, bin, runtime, dest, runtime);
    try copyRegular(io, cwd, "game.toml", dest, "game.toml");
    try copyFolder(alloc, io, dest, "assets");
    try copyFolder(alloc, io, dest, "scripts");
    // Verify the actual exported executable using a separate working directory.
    const executable_path = try std.fs.path.join(alloc, &.{ "dist", runtime });
    const executable = try cwd.realPathFileAlloc(io, executable_path, alloc);
    try process.runArgvIn(a, io, &.{ executable, "--ticks", "1" }, "dist");
    std.debug.print("Exported host headless game to dist/. Run the runtime from that directory. No Zig compiler or CLI is needed by the player.\n", .{});
}

fn gitOutput(a: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(a, io, .{ .argv = argv });
    defer a.free(result.stderr);
    errdefer a.free(result.stdout);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.PackageGitCommandFailed,
        else => return error.PackageGitCommandFailed,
    }
    return result.stdout;
}

pub fn pack(init: std.process.Init, dry_run: bool) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;
    _ = try @import("author_dependencies.zig").readManifest(a, io);
    try operation.acquire(io);
    defer operation.release(io);
    try operation.recover(a, io);
    const manifest = try @import("author_dependencies.zig").readManifest(a, io);
    const prefix = try gitOutput(a, io, &.{ "git", "rev-parse", "--show-prefix" });
    if (std.mem.trim(u8, prefix, " \r\n\t").len != 0) return error.PackageRepositoryRootRequired;
    const status = try gitOutput(a, io, &.{ "git", "status", "--porcelain", "--untracked-files=all" });
    if (std.mem.trim(u8, status, " \r\n\t").len != 0) {
        std.debug.print("Uncommitted package files:\n{s}\n", .{status});
        return error.PackageWorkingTreeDirty;
    }
    const head = std.mem.trim(u8, try gitOutput(a, io, &.{ "git", "rev-parse", "HEAD" }), " \r\n\t");
    if (!@import("community_source.zig").isCommit(head)) return error.InvalidPackageCommit;
    const tree = try gitOutput(a, io, &.{ "git", "ls-tree", "-r", "HEAD" });
    var records = std.mem.tokenizeScalar(u8, tree, '\n');
    while (records.next()) |record| {
        if (std.mem.startsWith(u8, record, "120000 ") or std.mem.startsWith(u8, record, "160000 ")) return error.UnsupportedPackageSourceEntry;
        const separator = std.mem.indexOfScalar(u8, record, '\t') orelse return error.UnsupportedPackageSourceEntry;
        const tracked_path = record[separator + 1 ..];
        for ([_][]const u8{ "zig-pkg/", ".zig-cache/", "zig-out/", ".zengy/", "package-dist/" }) |prefix| {
            if (std.mem.startsWith(u8, tracked_path, prefix)) return error.TrackedPackageBuildArtifact;
        }
    }
    for (manifest.requires) |requirement| {
        if (std.mem.startsWith(u8, requirement.source, "./") or std.mem.startsWith(u8, requirement.source, "../")) return error.LocalRequirementNotPublishable;
    }
    const zon = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", a, .limited(2 * 1024 * 1024));
    const sdk_decl = try @import("plugin_commands.zig").dependencyDeclaration(a, zon, "zengy");
    if (std.mem.indexOf(u8, sdk_decl, ".path") != null or std.mem.indexOf(u8, sdk_decl, ".hash") == null) return error.LocalSdkNotPublishable;
    // This preflight does not claim remote tag availability or authorize a release.
    try process.runArgv(a, io, &.{ "zig", "build", "test", "-Doptimize=ReleaseSafe" });
    const after_status = try gitOutput(a, io, &.{ "git", "status", "--porcelain", "--untracked-files=all" });
    if (std.mem.trim(u8, after_status, " \r\n\t").len != 0) {
        std.debug.print("Package tests modified versioned source or produced unignored files:\n{s}\n", .{after_status});
        return error.PackageWorkingTreeDirty;
    }
    const after_head = std.mem.trim(u8, try gitOutput(a, io, &.{ "git", "rev-parse", "HEAD" }), " \r\n\t");
    if (!std.mem.eql(u8, head, after_head)) return error.PackageRevisionChanged;
    if (dry_run) {
        std.debug.print("Package publication preflight: {s}@{s}, commit {s}. No tag or release created.\n", .{ manifest.name, manifest.version, head });
        return;
    }
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, "package-dist", .default_dir);
    errdefer cwd.deleteTree(io, "package-dist") catch {};
    const output = try std.fmt.allocPrint(a, "--output=package-dist/{s}-{s}.tar.gz", .{ manifest.name, manifest.version });
    try process.runArgv(a, io, &.{ "git", "archive", "--format=tar.gz", output, head });
    std.debug.print("Packed committed package source in package-dist/. No release published.\n", .{});
}

test "export content paths reject traversal and hidden paths" {
    try std.testing.expect(safeRelative("assets/models/hero.glb"));
    try std.testing.expect(!safeRelative("../secret"));
    try std.testing.expect(!safeRelative("assets/.env"));
    try std.testing.expect(!safeRelative("C:/secret"));
    try std.testing.expect(!safeRelative("assets\\secret"));
}
