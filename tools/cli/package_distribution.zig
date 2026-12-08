//! Portable package source archives. Publication is explicit; never create or push tags.
const std = @import("std");
const pkg = @import("pkg_manifest.zig");
const commands = @import("plugin_commands.zig");
const sources = @import("community_source.zig");
const process = @import("process.zig");
const operation = @import("project_operation.zig");

fn capture(a: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(a, io, .{ .argv = argv });
    switch (result.term) {
        .exited => |status| if (status != 0) return error.PackageGitCommandFailed,
        else => return error.PackageGitCommandFailed,
    }
    return std.mem.trim(u8, result.stdout, " \r\n\t");
}

const Plan = struct { name: []const u8, version: []const u8, commit: []const u8 };

fn validateSources(a: std.mem.Allocator, zon: []const u8) !void {
    const terminated = try a.dupeSentinel(u8, zon, 0);
    var tokenizer = std.zig.Tokenizer.init(terminated);
    var field = false;
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        const value = zon[token.loc.start..token.loc.end];
        if (field and (std.mem.eql(u8, value, "path") or std.mem.eql(u8, value, "@\"path\""))) return error.PublishLocalZigDependency;
        field = token.tag == .period;
    }
    const sdk = try commands.dependencyDeclaration(a, zon, "zengy");
    const prefix = "https://github.com/zengyengine/zengy/archive/";
    const start = std.mem.indexOf(u8, sdk, prefix) orelse return error.PublishImmutableSdkRequired;
    const tail = sdk[start + prefix.len ..];
    if (tail.len < 48 or !sources.isCommit(tail[0..40]) or !std.mem.startsWith(u8, tail[40..], ".tar.gz\"") or std.mem.indexOf(u8, sdk, ".hash") == null) return error.PublishImmutableSdkRequired;
}

fn plan(a: std.mem.Allocator, io: std.Io) !Plan {
    const cwd = std.Io.Dir.cwd();
    const manifest = try pkg.parse(a, try cwd.readFileAlloc(io, "zengy.toml", a, .limited(1024 * 1024)));
    if (manifest.integration == null) return error.MissingIntegrationMetadata;
    _ = try std.SemanticVersion.parse(manifest.version);
    if (manifest.name.len == 0 or manifest.name.len > 64 or manifest.name[0] < 'a' or manifest.name[0] > 'z') return error.InvalidPackageName;
    for (manifest.name) |c| if (!(c >= 'a' and c <= 'z') and !std.ascii.isDigit(c) and c != '-') return error.InvalidPackageName;
    for (manifest.requires) |requirement| {
        if (requirement.source.len == 0) continue;
        const source = sources.parse(a, requirement.source) catch return error.PublishImmutableRequirementRequired;
        if (!sources.isCommit(source.reference)) return error.PublishImmutableRequirementRequired;
    }
    const zon = try cwd.readFileAlloc(io, "build.zig.zon", a, .limited(2 * 1024 * 1024));
    if (!try commands.rootVersionMatches(a, zon, manifest.version)) return error.PackageVersionMismatch;
    try validateSources(a, zon);
    if ((try capture(a, io, &.{ "git", "rev-parse", "--show-prefix" })).len != 0) return error.PackageGitRootRequired;
    const status = try capture(a, io, &.{ "git", "status", "--porcelain", "--untracked-files=all" });
    if (status.len != 0) {
        std.debug.print("Uncommitted package files:\n{s}\n", .{status});
        return error.PackageWorkingTreeDirty;
    }
    const commit = try capture(a, io, &.{ "git", "rev-parse", "HEAD" });
    if (!sources.isCommit(commit)) return error.InvalidCommunityReference;
    const tracked = try capture(a, io, &.{ "git", "ls-files", "--stage", "-z" });
    var lines = std.mem.tokenizeScalar(u8, tracked, 0);
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "120000 ") or std.mem.startsWith(u8, line, "160000 ")) return error.PackageLinkOrSubmoduleUnsupported;
        const separator = std.mem.indexOfScalar(u8, line, '\t') orelse return error.UnsupportedPackageSourceEntry;
        const tracked_path = line[separator + 1 ..];
        var components = std.mem.splitScalar(u8, tracked_path, '/');
        while (components.next()) |component| {
            for ([_][]const u8{ "zig-pkg", ".zig-cache", "zig-out", ".zengy", "package-dist" }) |reserved| {
                if (std.mem.eql(u8, component, reserved)) return error.TrackedPackageBuildArtifact;
            }
            if (std.mem.eql(u8, component, ".gitattributes")) return error.PackageArchiveAttributesUnsupported;
        }
    }
    _ = try capture(a, io, &.{ "git", "ls-files", "--error-unmatch", "zengy.toml", "build.zig.zon", "build.zig" });
    return .{ .name = manifest.name, .version = manifest.version, .commit = commit };
}

fn validateBuild(a: std.mem.Allocator, io: std.Io, selected: Plan) !void {
    try process.runArgv(a, io, &.{ "zig", "build", "test", "-Doptimize=ReleaseSafe" });
    const checked = try plan(a, io);
    if (!std.mem.eql(u8, checked.commit, selected.commit)) return error.PackageRevisionChanged;
}

fn pack(a: std.mem.Allocator, io: std.Io, selected: Plan) ![]const u8 {
    try validateBuild(a, io, selected);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, ".zengy/package-dist");
    const archive_root = try cwd.openDir(io, ".zengy/package-dist", .{ .follow_symlinks = false });
    defer archive_root.close(io);
    const stem = try std.fmt.allocPrint(a, "{s}-{s}-{s}", .{ selected.name, selected.version, selected.commit[0..12] });
    // Packing before publishing is a normal workflow. Reserve a new output
    // directory rather than overwriting or trusting an earlier archive.
    const folder = blk: {
        var index: usize = 0;
        while (index < 1000) : (index += 1) {
            const name = if (index == 0) stem else try std.fmt.allocPrint(a, "{s}-{d}", .{ stem, index });
            archive_root.createDir(io, name, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            break :blk try std.fmt.allocPrint(a, ".zengy/package-dist/{s}", .{name});
        }
        return error.PackageArchiveSlotsExhausted;
    };
    errdefer cwd.deleteTree(io, folder) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/{s}-{s}.tar.gz", .{ folder, selected.name, selected.version });
    try process.runArgv(a, io, &.{ "git", "archive", "--format=tar.gz", try std.fmt.allocPrint(a, "--output={s}", .{path}), selected.commit });
    std.debug.print("Package source archive: {s}\nCommit: {s}\n", .{ path, selected.commit });
    return path;
}

pub fn dispatch(init: std.process.Init, args: anytype, action: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;
    if ((try @import("project.zig").managedProfile(a, io)) != null or !process.cwdFileExists(io, "zengy.toml")) return error.ManagedPackageRequired;
    var repository: ?[]const u8 = null;
    var dry = false;
    var confirm = false;
    if (std.mem.eql(u8, action, "publish")) {
        while (args.next()) |flag| {
            if (std.mem.eql(u8, flag, "--repo") and repository == null) {
                repository = args.next() orelse return error.MissingPackageRepository;
            } else if (std.mem.eql(u8, flag, "--dry-run") and !dry) {
                dry = true;
            } else if (std.mem.eql(u8, flag, "--confirm") and !confirm) {
                confirm = true;
            } else return error.InvalidPublishArguments;
        }
        if (repository == null or dry == confirm) return error.PublishExplicitModeRequired;
    } else if (args.next() != null) return error.InvalidPackageArguments;
    try operation.acquire(io);
    defer operation.release(io);
    try operation.recover(a, io);
    const selected = try plan(a, io);
    if (repository == null) {
        _ = try pack(a, io, selected);
        return;
    }
    const tag = try std.fmt.allocPrint(a, "v{s}", .{selected.version});
    const source = try sources.parse(a, try std.fmt.allocPrint(a, "{s}@{s}", .{ repository.?, tag }));
    if (!std.mem.eql(u8, selected.commit, try sources.resolveCommit(a, io, source))) return error.PublishTagCommitMismatch;
    const repo = source.repository["https://github.com/".len..];
    std.debug.print("Publication plan: {s} {s} -> {s}\n", .{ repo, tag, selected.commit });
    if (dry) {
        try validateBuild(a, io, selected);
        if (!std.mem.eql(u8, selected.commit, try sources.resolveCommit(a, io, source))) return error.PublishTagCommitMismatch;
        std.debug.print("Dry run passed local, build and remote tag checks. No release created.\n", .{});
        return;
    }
    const path = try pack(a, io, selected);
    if (!std.mem.eql(u8, selected.commit, try sources.resolveCommit(a, io, source))) return error.PublishTagCommitMismatch;
    const version = try std.SemanticVersion.parse(selected.version);
    if (version.pre != null) {
        try process.runArgv(a, io, &.{ "gh", "release", "create", tag, "--repo", repo, "--verify-tag", "--generate-notes", "--prerelease", path });
    } else {
        try process.runArgv(a, io, &.{ "gh", "release", "create", tag, "--repo", repo, "--verify-tag", "--generate-notes", path });
    }
}
