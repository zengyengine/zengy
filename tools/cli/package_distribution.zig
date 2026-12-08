//! Reproducible source archives and read-only publication preflight.
const std = @import("std");
const process = @import("process.zig");
const parser = @import("pkg_manifest.zig");
const commands = @import("plugin_commands.zig");
const operation = @import("project_operation.zig");

fn capture(a: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(a, io, .{ .argv = argv });
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("{s}", .{result.stderr});
            return error.GitCommandFailed;
        },
        else => return error.GitCommandFailed,
    }
    return std.mem.trim(u8, result.stdout, " \r\n\t");
}

fn cleanCommit(a: std.mem.Allocator, io: std.Io) ![]const u8 {
    const prefix = try capture(a, io, &.{ "git", "rev-parse", "--show-prefix" });
    if (prefix.len != 0) return error.PackageRepositoryRootRequired;
    if ((try capture(a, io, &.{ "git", "status", "--porcelain", "--untracked-files=all" })).len != 0) return error.PackageWorkingTreeDirty;
    const commit = try capture(a, io, &.{ "git", "rev-parse", "HEAD" });
    if (!@import("community_source.zig").isCommit(commit)) return error.InvalidPackageCommit;
    // Ensure the package entry files actually belong to this revision.
    for ([_][]const u8{ "zengy.toml", "build.zig", "build.zig.zon" }) |file| {
        _ = try capture(a, io, &.{ "git", "ls-files", "--error-unmatch", "--", file });
    }
    return commit;
}

pub fn dispatch(init: std.process.Init, args: anytype, action: []const u8) !void {
    const publish = std.mem.eql(u8, action, "publish");
    if (publish) {
        const flag = args.next() orelse return error.PublicationRequiresDryRun;
        if (!std.mem.eql(u8, flag, "--dry-run")) return error.PublicationRequiresDryRun;
    }
    if (args.next() != null) return error.InvalidPackageArguments;
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    try operation.acquire(io);
    defer operation.release(io);
    const raw = try cwd.readFileAlloc(io, "zengy.toml", a, .limited(1024 * 1024));
    const manifest = try parser.parse(a, raw);
    if (manifest.integration == null or manifest.name.len == 0 or manifest.version.len == 0 or
        !std.mem.eql(u8, manifest.engine, @import("catalog.zig").engine_version)) return error.InvalidManagedPackage;
    for (manifest.requires) |requirement| {
        if (std.mem.startsWith(u8, requirement.source, "./") or std.mem.startsWith(u8, requirement.source, "../")) return error.PackageHasLocalRequirement;
    }
    const commit = try cleanCommit(a, io);
    const zon = try cwd.readFileAlloc(io, "build.zig.zon", a, .limited(2 * 1024 * 1024));
    const dependency = try commands.dependencyDeclaration(a, zon, "zengy");
    if (publish and std.mem.indexOf(u8, dependency, ".path") != null) return error.PackageSdkMustBePortable;
    try @import("install.zig").validateRequirements(a, io, manifest.requires, manifest.name);
    try process.runArgv(a, io, &.{ "zig", "build", "test", "-Doptimize=ReleaseSafe" });
    if (!std.mem.eql(u8, commit, try cleanCommit(a, io))) return error.PackageRevisionChanged;
    if (publish) {
        const tag = try std.fmt.allocPrint(a, "refs/tags/v{s}^{{commit}}", .{manifest.version});
        const tagged = try capture(a, io, &.{ "git", "rev-parse", "--verify", tag });
        if (!std.mem.eql(u8, commit, tagged)) return error.PackageTagMismatch;
        std.debug.print("Publication preflight passed for {s}@{s} ({s}). No tag or release created. Remote publication and consumer archive validation are separate.\n", .{manifest.name,manifest.version,commit});
        return;
    }
    try cwd.createDirPath(io, ".zengy/pack");
    const path = try std.fmt.allocPrint(a, ".zengy/pack/{s}-{s}-{s}.tar.gz", .{manifest.name,manifest.version,commit[0..12]});
    const file = try cwd.createFile(io, path, .{ .exclusive = true });
    file.close(io);
    errdefer cwd.deleteFile(io, path) catch {};
    const output = try std.fmt.allocPrint(a, "--output={s}", .{path});
    try process.runArgv(a, io, &.{ "git", "archive", "--format=tar.gz", output, commit });
    std.debug.print("Packed tracked source from {s}: {s}\n", .{commit,path});
    if (std.mem.indexOf(u8, dependency, ".path") != null) std.debug.print("Development archive only: local SDK dependency is not portable.\n", .{});
}
