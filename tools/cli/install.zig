//! Package installation: official packages, plugin specs, `game.toml` installs and manifest provisioning.

const std = @import("std");
const builtin = @import("builtin");
const toml_format = @import("toml_format");
const pkg_manifest = @import("pkg_manifest.zig");
const engine_range = @import("engine_range.zig");
const OfficialPackageInfo = @import("catalog.zig").OfficialPackageInfo;
const runShell = @import("process.zig").runShell;
const hasCommand = @import("process.zig").hasCommand;
const fileExists = @import("process.zig").fileExists;
const runArgv = @import("process.zig").runArgv;
const cwdFileExists = @import("process.zig").cwdFileExists;
const runArgvIn = @import("process.zig").runArgvIn;
const writeFileRelative = @import("project.zig").writeFileRelative;

fn excludedArtifactSource(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".git") or std.mem.eql(u8, part, ".zig-cache") or std.mem.eql(u8, part, "zig-out") or std.mem.eql(u8, part, "target") or std.mem.eql(u8, part, "zig-pkg") or std.mem.eql(u8, part, ".zengy")) return true;
    }
    return false;
}

fn pathLessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn updateDirectoryDigest(allocator: std.mem.Allocator, io: std.Io, hasher: *std.crypto.hash.sha2.Sha256, root_path: []const u8) !void {
    var root = try std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true, .follow_symlinks = false });
    defer root.close(io);
    var walker = try root.walk(allocator);
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or excludedArtifactSource(entry.path)) continue;
        try paths.append(allocator, try allocator.dupe(u8, entry.path));
    }
    defer for (paths.items) |path| allocator.free(path);
    std.mem.sort([]const u8, paths.items, {}, pathLessThan);
    for (paths.items) |path| {
        const bytes = try root.readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(bytes);
        hasher.update(path);
        hasher.update("\x00");
        hasher.update(bytes);
        hasher.update("\x00");
    }
}

/// Compute a stable host-specific native build slot from SDK and package source identity.
pub fn nativeArtifactRevision(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo, sdk_revision: []const u8) ![]const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(if (sdk_revision.len == 0) @import("catalog.zig").engine_version else sdk_revision);
    hasher.update("\x00");
    hasher.update(pkg.name);
    hasher.update("\x00");
    if (pkg.local_path) |path| {
        try updateDirectoryDigest(allocator, io, &hasher, path);
    } else {
        hasher.update(pkg.commit);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, hex[0..40]);
}

fn fetchArchiveHash(allocator: std.mem.Allocator, io: std.Io, url: []const u8) ![]u8 {
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "zig", "fetch", url } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("Package archive verification failed: {s}\n", .{result.stderr});
            return error.PackageDownloadFailed;
        },
        else => return error.PackageDownloadFailed,
    }
    return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \t\r\n"));
}

/// Verify that the immutable package archive matches the hash recorded in its source pin.
fn verifyPackageArchive(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo) !void {
    const hash = try fetchArchiveHash(allocator, io, pkg.url);
    defer allocator.free(hash);
    if (!std.mem.eql(u8, hash, pkg.zig_hash)) {
        std.debug.print("Package hash mismatch for '{s}': expected {s}, got {s}\n", .{ pkg.name, pkg.zig_hash, hash });
        return error.PackageHashMismatch;
    }
}

fn findNativeLibrary(allocator: std.mem.Allocator, io: std.Io, directory: []const u8) ![]const u8 {
    var installed = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
    defer installed.close(io);
    var iter = installed.iterate();
    var library: ?[]u8 = null;
    defer if (library) |name| allocator.free(name);
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file or !isPluginLib(entry.name)) continue;
        if (library != null) return error.AmbiguousNativePluginEntry;
        for (entry.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidPluginEntry;
        library = try allocator.dupe(u8, entry.name);
    }
    return allocator.dupe(u8, library orelse return error.PluginBuildOutputMissing);
}

fn existingNativeLibrary(allocator: std.mem.Allocator, io: std.Io, directory: []const u8, revision: []const u8) !?[]const u8 {
    const receipt = try std.fmt.allocPrint(allocator, "{s}/entry.txt", .{directory});
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, receipt, allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    const value = std.mem.trim(u8, bytes, " \r\n\t");
    const separator = std.mem.indexOfScalar(u8, value, '/') orelse return error.InvalidPluginEntry;
    const name = value[separator + 1 ..];
    if (!std.mem.eql(u8, value[0..separator], revision) or !isPluginLib(name)) return error.ArtifactRevisionCollision;
    const library = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ directory, name });
    if (!fileExists(allocator, io, ".", library)) return error.PluginBuildOutputMissing;
    return @as(?[]const u8, try allocator.dupe(u8, name));
}

/// Capture immutable Zig content hashes for every artifact declared by a package.
/// Hash all platforms so the lock remains portable when restored on another host.
fn pinExternalDependencies(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo, manifest_bytes: []const u8) !OfficialPackageInfo {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const manifest = try pkg_manifest.parse(a, manifest_bytes);
    const pins = try a.alloc(@import("catalog.zig").ExternalDependency, manifest.dependencies.len);
    for (manifest.dependencies, 0..) |dependency, index| {
        pins[index] = .{
            .name = dependency.name,
            .url = dependency.url,
            .zig_hash = try fetchArchiveHash(a, io, dependency.url),
            .platforms = dependency.platforms,
        };
    }
    var result = pkg;
    const copied_pins = try allocator.dupe(@import("catalog.zig").ExternalDependency, pins);
    // The pin fields point into the temporary parse arena; duplicate their nested slices too.
    for (copied_pins, pins) |*pin, original| {
        pin.name = try allocator.dupe(u8, original.name);
        pin.url = try allocator.dupe(u8, original.url);
        pin.zig_hash = try allocator.dupe(u8, original.zig_hash);
        const platforms = try allocator.alloc([]const u8, original.platforms.len);
        for (original.platforms, 0..) |platform, i| platforms[i] = try allocator.dupe(u8, platform);
        pin.platforms = platforms;
    }
    result.external_dependencies = copied_pins;
    return result;
}

/// Materialize the verified native plugin revision in an isolated, commit-addressed cache.
fn installNativeOfficial(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo) !void {
    const cache_dir = try std.fmt.allocPrint(allocator, ".zengy/cache/official/{s}/{s}", .{ pkg.name, pkg.commit });
    defer allocator.free(cache_dir);
    try std.Io.Dir.cwd().createDirPath(io, cache_dir);
    if (!fileExists(allocator, io, cache_dir, ".git")) {
        try runArgvIn(allocator, io, &.{ "git", "init", "." }, cache_dir);
    } else {
        const status = try std.process.run(allocator, io, .{
            .argv = &.{ "git", "status", "--porcelain", "--untracked-files=all" },
            .cwd = .{ .path = cache_dir },
        });
        defer allocator.free(status.stdout);
        defer allocator.free(status.stderr);
        switch (status.term) {
            .exited => |code| if (code != 0) return error.PackageCacheInvalid,
            else => return error.PackageCacheInvalid,
        }
        if (status.stdout.len != 0) return error.PackageCacheModified;
    }
    try runArgvIn(allocator, io, &.{ "git", "fetch", "--depth=1", pkg.repository, pkg.commit }, cache_dir);
    try runArgvIn(allocator, io, &.{ "git", "checkout", "--detach", pkg.commit }, cache_dir);
    const revision = if (pkg.artifact_revision.len != 0)
        try @import("catalog.zig").hostArtifactRevision(allocator, pkg.artifact_revision, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch))
    else
        pkg.commit;
    const destination = try std.fmt.allocPrint(allocator, ".zengy/plugins/{s}/{s}", .{ pkg.name, revision });
    defer allocator.free(destination);
    const staging = try std.fmt.allocPrint(allocator, ".zengy/plugins/{s}/.stage-{s}", .{ pkg.name, revision });
    defer std.Io.Dir.cwd().deleteTree(io, staging) catch {};
    var library = try existingNativeLibrary(allocator, io, destination, revision);
    defer if (library) |name| allocator.free(name);
    if (library == null) {
        try std.Io.Dir.cwd().deleteTree(io, staging);
        if (std.Io.Dir.cwd().access(io, destination, .{})) |_| {
            return error.ArtifactRevisionCollision;
        } else |err| if (err != error.FileNotFound) return err;
        try compileAndInstallPluginDirTo(allocator, io, cache_dir, pkg.name, staging);
        library = try findNativeLibrary(allocator, io, staging);
        const receipt = try std.fmt.allocPrint(allocator, "{s}/entry.txt", .{staging});
        const value = try std.fmt.allocPrint(allocator, "{s}/{s}\n", .{ revision, library.? });
        try writeFileRelative(io, receipt, value);
    }
    const name = library.?;
    try provisionPackageDirWithPins(allocator, io, cache_dir, pkg.external_dependencies);
    const revision_receipt = try std.fmt.allocPrint(allocator, "{s}/entry.txt", .{destination});
    defer allocator.free(revision_receipt);
    if (!fileExists(allocator, io, ".", revision_receipt)) {
        try std.Io.Dir.cwd().rename(staging, std.Io.Dir.cwd(), destination, io);
    }
    const receipt = try std.fmt.allocPrint(allocator, ".zengy/plugins/{s}/entry.txt", .{pkg.name});
    defer allocator.free(receipt);
    const value = try std.fmt.allocPrint(allocator, "{s}/{s}\n", .{ revision, name });
    defer allocator.free(value);
    if (fileExists(allocator, io, ".", revision_receipt)) {
        const verified = try existingNativeLibrary(allocator, io, destination, revision);
        if (verified) |verified_name| allocator.free(verified_name) else return error.PluginBuildOutputMissing;
    } else try writeFileRelative(io, revision_receipt, value);
    try writeFileRelative(io, receipt, value);
    if ((try @import("project.zig").managedProfile(allocator, io)) != null) {
        std.debug.print("[zengy] Installed '{s}'. Managed composition selects this provider automatically.\n", .{pkg.name});
    } else {
        std.debug.print("[zengy] Installed '{s}'. Select it explicitly in game.toml plugins to activate it.\n", .{pkg.name});
    }
}

/// Materialize a verified package commit in a CLI-owned source cache for declarative provisioning.
fn materializePackageSource(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo) ![]const u8 {
    if (pkg.repository.len == 0 or pkg.commit.len != 40) return error.InvalidCommunityPackageIdentity;
    const dir = try std.fmt.allocPrint(allocator, ".zengy/cache/community/{s}/{s}", .{ pkg.name, pkg.commit });
    try std.Io.Dir.cwd().createDirPath(io, dir);
    if (!fileExists(allocator, io, dir, ".git")) {
        try runArgvIn(allocator, io, &.{ "git", "init", "." }, dir);
    } else {
        const status = try std.process.run(allocator, io, .{ .argv = &.{ "git", "status", "--porcelain", "--untracked-files=all" }, .cwd = .{ .path = dir } });
        defer allocator.free(status.stdout);
        defer allocator.free(status.stderr);
        switch (status.term) {
            .exited => |code| if (code != 0 or status.stdout.len != 0) return error.PackageCacheModified,
            else => return error.PackageCacheInvalid,
        }
    }
    try runArgvIn(allocator, io, &.{ "git", "fetch", "--depth=1", pkg.repository, pkg.commit }, dir);
    try runArgvIn(allocator, io, &.{ "git", "checkout", "--detach", pkg.commit }, dir);
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .cwd = .{ .path = dir } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0 or !std.mem.eql(u8, std.mem.trim(u8, result.stdout, " \r\n\t"), pkg.commit)) return error.PackageCacheInvalid,
        else => return error.PackageCacheInvalid,
    }
    return dir;
}

/// Resolve a locked package to its editable directory or exact immutable commit cache.
pub fn materializeLockedPackageSource(allocator: std.mem.Allocator, io: std.Io, entry: @import("catalog.zig").LockEntry) ![]const u8 {
    if (entry.local_path) |path| return path;
    const package = try @import("catalog.zig").packageFromLock(allocator, entry);
    return materializePackageSource(allocator, io, package);
}

/// Build editable native sources into an isolated local cache. No Git pin or
/// immutable receipt is fabricated for a local directory.
fn installNativeLocal(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo, provision: bool) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = pkg.local_path orelse return error.InvalidLocalPackagePath;
    const source_revision = if (pkg.artifact_revision.len != 0) pkg.artifact_revision else try nativeArtifactRevision(a, io, pkg, "");
    const revision = try @import("catalog.zig").hostArtifactRevision(a, source_revision, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch));
    const staging = try std.fmt.allocPrint(a, ".zengy/plugins/{s}/.stage-{s}", .{ pkg.name, revision });
    const destination = try std.fmt.allocPrint(a, ".zengy/plugins/{s}/{s}", .{ pkg.name, revision });
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, staging);
    defer cwd.deleteTree(io, staging) catch {};
    if (try existingNativeLibrary(a, io, destination, revision)) |existing| {
        defer a.free(existing);
        if (provision) try provisionPackageDirWithPins(a, io, source, pkg.external_dependencies);
        return;
    }
    if (cwd.access(io, destination, .{})) |_| return error.ArtifactRevisionCollision else |err| if (err != error.FileNotFound) return err;
    try compileAndInstallPluginDirTo(a, io, source, pkg.name, staging);
    const name = try findNativeLibrary(a, io, staging);
    defer a.free(name);
    const receipt = try std.fmt.allocPrint(a, "{s}/entry.txt", .{staging});
    const value = try std.fmt.allocPrint(a, "{s}/{s}\n", .{ revision, name });
    try writeFileRelative(io, receipt, value);
    if (provision) try provisionPackageDirWithPins(a, io, source, pkg.external_dependencies);
    try cwd.rename(staging, cwd, destination, io);
}

/// Rebuild local native packages before each managed run, after the composer
/// has checked that the editable integration manifests still match the lock.
pub fn refreshLocalNative(allocator: std.mem.Allocator, io: std.Io) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = @import("catalog.zig");
    var lock = try catalog.readLock(a, io);
    const entries = try a.dupe(catalog.LockEntry, lock.packages);
    var changed = false;
    for (entries) |*entry| {
        if (entry.local_path == null or entry.kind != .native_plugin) continue;
        var package = try catalog.packageFromLock(a, entry.*);
        const source_revision = try nativeArtifactRevision(a, io, package, lock.sdk_revision);
        const slot = try catalog.hostArtifactRevision(a, source_revision, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch));
        const directory = try std.fmt.allocPrint(a, ".zengy/plugins/{s}/{s}", .{ entry.name, slot });
        const present = try existingNativeLibrary(a, io, directory, slot);
        if (present) |name| a.free(name);
        if (std.mem.eql(u8, entry.artifact_revision, source_revision) and present != null) continue;
        package.artifact_revision = source_revision;
        try installNativeLocal(a, io, package, false);
        entry.artifact_revision = source_revision;
        changed = true;
    }
    if (changed) {
        lock.packages = entries;
        try catalog.writeLock(a, io, lock);
        const generated = try @import("composer.zig").renderLockForProject(a, io, lock);
        try @import("composer.zig").writeGenerated(io, generated);
    }
}

/// Rebuild locked native packages against a clean local SDK checkout. The lock
/// caller publishes the returned artifact revisions only after all builds pass.
pub fn rebindNativePackages(allocator: std.mem.Allocator, io: std.Io, lock: *@import("catalog.zig").Lock, sdk_path: []const u8, sdk_revision: []const u8) !void {
    const catalog = @import("catalog.zig");
    const entries = try allocator.dupe(catalog.LockEntry, lock.packages);
    const previous_fork = g_fork_path;
    g_fork_path = sdk_path;
    defer g_fork_path = previous_fork;
    for (entries) |*entry| {
        if (entry.kind != .native_plugin) continue;
        const pkg = try catalog.packageFromLock(allocator, entry.*);
        const revision = try nativeArtifactRevision(allocator, io, pkg, sdk_revision);
        entry.artifact_revision = revision;
        const slot = try catalog.hostArtifactRevision(allocator, revision, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch));
        const stage = try std.fmt.allocPrint(allocator, ".zengy/plugins/{s}/{s}", .{ entry.name, slot });
        const receipt = try std.fmt.allocPrint(allocator, "{s}/entry.txt", .{stage});
        if (fileExists(allocator, io, ".", receipt)) {
            entry.artifact_revision = revision;
            continue;
        }
        // This revision is not selected by the current lock. Remove a partial
        // remnant from a prior failed attempt before building into its slot.
        try std.Io.Dir.cwd().deleteTree(io, stage);
        var bound = pkg;
        bound.artifact_revision = revision;
        if (bound.local_path != null) {
            try installNativeLocal(allocator, io, bound, false);
        } else {
            try installNativeOfficial(allocator, io, bound);
        }
    }
    lock.packages = entries;
    lock.sdk_revision = sdk_revision;
}

/// Read metadata from the exact verified source commit, not a mutable branch.
fn integrationManifest(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo) ![]const u8 {
    const dir = try std.fmt.allocPrint(allocator, ".zengy/cache/metadata/{s}/{s}", .{ pkg.name, pkg.commit });
    defer allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    if (!fileExists(allocator, io, dir, "HEAD")) try runArgvIn(allocator, io, &.{ "git", "init", "--bare", "." }, dir);
    try runArgvIn(allocator, io, &.{ "git", "fetch", "--depth=1", pkg.repository, pkg.commit }, dir);
    const object = try std.fmt.allocPrint(allocator, "{s}:zengy.toml", .{pkg.commit});
    defer allocator.free(object);
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "git", "show", object }, .cwd = .{ .path = dir } });
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            allocator.free(result.stdout);
            return error.MissingIntegrationMetadata;
        },
        else => {
            allocator.free(result.stdout);
            return error.MissingIntegrationMetadata;
        },
    }
    if (result.stdout.len > 1024 * 1024) {
        allocator.free(result.stdout);
        return error.PackageManifestTooLarge;
    }
    return result.stdout;
}

/// Add an editable local package and its complete declared graph.
pub fn installLocalManaged(allocator: std.mem.Allocator, io: std.Io, source: []const u8) !void {
    try installManagedSource(allocator, io, source, true);
}

fn installLocalAlias(a: std.mem.Allocator, io: std.Io, package: OfficialPackageInfo) !void {
    const commands = @import("plugin_commands.zig");
    const path = package.local_path orelse return error.InvalidLocalPackagePath;
    if (!@import("catalog.zig").validLocalPath(path)) return error.InvalidLocalPackagePath;
    for ([_][]const u8{ "build.zig", "build.zig.zon" }) |file| {
        const full = try std.fs.path.join(a, &.{ path, file });
        defer a.free(full);
        try std.Io.Dir.cwd().access(io, full, .{});
    }
    const original = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", a, .limited(2 * 1024 * 1024));
    defer a.free(original);
    const removed = if (try commands.hasDependency(a, original, package.module)) try commands.removeDependencyField(a, original, package.module) else null;
    defer if (removed) |source| a.free(source);
    const updated = try commands.addPathDependencyField(a, removed orelse original, package.module, path);
    defer a.free(updated);
    try commands.validateZon(a, updated);
    try commands.writeZonAtomically(io, "build.zig.zon", updated);
    try provisionPackageDirWithPins(a, io, path, package.external_dependencies);
}

/// Add a pinned GitHub package and its complete declared graph.
pub fn installCommunity(allocator: std.mem.Allocator, io: std.Io, spec: []const u8) !void {
    try installManagedSource(allocator, io, spec, false);
}

const ManagedPlanner = struct {
    const Catalog = @import("catalog.zig");
    const Sources = @import("community_source.zig");
    a: std.mem.Allocator,
    io: std.Io,
    lock: Catalog.Lock,
    visiting: std.StringHashMapUnmanaged(void) = .empty,
    selected: std.ArrayList(OfficialPackageInfo) = .empty,
    visits: usize = 0,
    /// Network-facing steps. Production uses the defaults; tests substitute in-memory fixtures.
    fetch: Fetch = .{},

    const Fetch = struct {
        commit: *const fn (allocator: std.mem.Allocator, io: std.Io, source: @import("community_source.zig").Source) anyerror![]const u8 = @import("community_source.zig").resolveCommit,
        version_tags: *const fn (allocator: std.mem.Allocator, io: std.Io, repository: []const u8) anyerror![]@import("community_source.zig").VersionTag = @import("community_source.zig").listVersionTagsDescending,
        archive_hash: *const fn (allocator: std.mem.Allocator, io: std.Io, url: []const u8) anyerror![]u8 = fetchArchiveHash,
        manifest: *const fn (allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo) anyerror![]const u8 = integrationManifest,
    };

    const PrefetchedRemote = struct {
        commit: []const u8,
        manifest_bytes: []const u8,
    };

    fn record(self: *ManagedPlanner, package: OfficialPackageInfo, bytes: []const u8) !void {
        for (self.selected.items) |existing| {
            if (!std.mem.eql(u8, existing.name, package.name)) continue;
            if (!std.mem.eql(u8, existing.version, package.version)) return error.PackageVersionConflict;
            return;
        }
        self.lock = try Catalog.mergeLock(self.a, self.lock, &.{package});
        const entries = try self.a.dupe(Catalog.LockEntry, self.lock.packages);
        for (entries) |*entry| {
            if (!std.mem.eql(u8, entry.name, package.name)) continue;
            if (entry.integration_manifest.len != 0 and !std.mem.eql(u8, entry.integration_manifest, bytes)) return error.PackageIntegrationChanged;
            entry.integration_manifest = bytes;
        }
        self.lock.packages = entries;
        try self.selected.append(self.a, package);
    }

    /// Resolves a requirement with no explicit source through the GitHub organization convention.
    fn visitGitHub(self: *ManagedPlanner, requirement: pkg_manifest.PackageRequirement, depth: usize) !void {
        const spec = try std.fmt.allocPrint(self.a, "{s}@{s}", .{ requirement.name, requirement.version });
        _ = try self.visitOfficial(spec, depth, requirement);
    }

    /// Resolves an official `name` or `name@version` and applies the lock pin, if any.
    /// For unlocked bare `name` requests, selects the newest stable tag whose `engine` range satisfies
    /// `self.lock.sdk_version`.
    fn visitOfficial(self: *ManagedPlanner, spec: []const u8, depth: usize, expected: ?pkg_manifest.PackageRequirement) !OfficialPackageInfo {
        const at = std.mem.indexOfScalar(u8, spec, '@');
        const name = if (at) |index| spec[0..index] else spec;
        const requested: ?[]const u8 = if (at) |index| spec[index + 1 ..] else null;
        for (self.selected.items) |existing| {
            if (!std.mem.eql(u8, existing.name, name)) continue;
            if (requested) |version| if (!std.mem.eql(u8, version, existing.version)) return error.PackageVersionConflict;
            return existing;
        }
        for (self.lock.packages) |entry| {
            if (!std.mem.eql(u8, entry.name, name)) continue;
            if (requested) |version| {
                if (!std.mem.eql(u8, version, entry.version)) return error.PackageLockConflict;
            }
            const source_spec = try std.fmt.allocPrint(self.a, "zengyengine/{s}@v{s}", .{ name, entry.version });
            const package = try self.visit(source_spec, false, depth, expected);
            if (!std.mem.eql(u8, package.commit, entry.commit)) return error.PackageLockConflict;
            return package;
        }
        if (requested) |version| {
            const source_spec = try std.fmt.allocPrint(self.a, "zengyengine/{s}@v{s}", .{ name, version });
            return self.visit(source_spec, false, depth, expected);
        }

        const repository = try std.fmt.allocPrint(self.a, "https://github.com/zengyengine/{s}", .{name});
        const tags = try self.fetch.version_tags(self.a, self.io, repository);
        defer Sources.freeVersionTags(self.a, tags);
        var saw_incompatible = false;
        var first_err: ?anyerror = null;
        for (tags) |tag| {
            const probe: OfficialPackageInfo = .{
                .name = name,
                .module = "",
                .summary = "",
                .repository = repository,
                .kind = .zig_module,
                .commit = tag.commit,
                .community = true,
            };
            const bytes = self.fetch.manifest(self.a, self.io, probe) catch |err| switch (err) {
                error.MissingIntegrationMetadata, error.PackageManifestTooLarge => {
                    if (first_err == null) first_err = err;
                    continue;
                },
                else => return err,
            };
            const metadata = pkg_manifest.parse(self.a, bytes) catch |err| {
                if (first_err == null) first_err = err;
                continue;
            };
            if (metadata.integration == null) {
                if (first_err == null) first_err = error.MissingIntegrationMetadata;
                continue;
            }
            if (!(engine_range.satisfies(metadata.engine, self.lock.sdk_version) catch false)) {
                saw_incompatible = true;
                continue;
            }
            const source_spec = try std.fmt.allocPrint(self.a, "zengyengine/{s}@{s}", .{ name, tag.tag });
            return self.visitPrefetched(source_spec, false, depth, expected, .{
                .commit = tag.commit,
                .manifest_bytes = bytes,
            });
        }
        if (saw_incompatible) return error.IncompatibleCommunitySdk;
        if (first_err) |err| return err;
        return error.CommunityTagNotFound;
    }

    fn visit(self: *ManagedPlanner, spec: []const u8, local: bool, depth: usize, expected: ?pkg_manifest.PackageRequirement) anyerror!OfficialPackageInfo {
        return self.visitPrefetched(spec, local, depth, expected, null);
    }

    fn visitPrefetched(
        self: *ManagedPlanner,
        spec: []const u8,
        local: bool,
        depth: usize,
        expected: ?pkg_manifest.PackageRequirement,
        prefetched: ?PrefetchedRemote,
    ) anyerror!OfficialPackageInfo {
        if (depth > 128 or self.visits >= 2048) return error.PackageGraphTooLarge;
        self.visits += 1;
        const a = self.a;
        const io = self.io;
        var package: OfficialPackageInfo = .{ .name = "community-source", .module = "", .summary = "", .repository = "", .kind = .zig_module };
        const bytes = if (local) blk: {
            const root = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
            const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, spec, a);
            if (std.mem.eql(u8, root, absolute)) return error.CannotInstallProjectIntoItself;
            const relative = try std.fs.path.relativeAlloc(a, root, null, root, absolute);
            for (relative) |*c| if (c.* == '\\') {
                c.* = '/';
            };
            if (!Catalog.validLocalPath(relative)) return error.InvalidLocalPackagePath;
            package.local_path = relative;
            const metadata_path = try std.fs.path.join(a, &.{ relative, "zengy.toml" });
            break :blk try std.Io.Dir.cwd().readFileAlloc(io, metadata_path, a, .limited(1024 * 1024));
        } else blk: {
            const source = try Sources.parse(a, spec);
            package.repository = source.repository;
            package.commit = if (prefetched) |p| try a.dupe(u8, p.commit) else try self.fetch.commit(a, io, source);
            package.url = try std.fmt.allocPrint(a, "{s}/archive/{s}.tar.gz", .{ source.repository, package.commit });
            package.community = true;
            package.zig_hash = try self.fetch.archive_hash(a, io, package.url);
            break :blk if (prefetched) |p| p.manifest_bytes else try self.fetch.manifest(a, io, package);
        };
        const metadata = try pkg_manifest.parse(a, bytes);
        const integration = metadata.integration orelse return error.MissingIntegrationMetadata;
        if (!(engine_range.satisfies(metadata.engine, self.lock.sdk_version) catch false)) return error.IncompatibleCommunitySdk;
        _ = std.SemanticVersion.parse(metadata.version) catch return error.InvalidPackageVersion;
        package.name = metadata.name;
        package.version = metadata.version;
        if (expected) |requirement| {
            if (!std.mem.eql(u8, requirement.name, package.name) or !std.mem.eql(u8, requirement.version, package.version)) return error.PackageRequirementMismatch;
        }
        if (integration.registration == .native_plugin) {
            package.kind = .native_plugin;
            const alias = try a.dupe(u8, metadata.name);
            for (alias) |*c| if (c.* == '-') {
                c.* = '_';
            };
            package.module = alias;
        } else package.module = integration.module;
        if (self.visiting.contains(package.name)) return error.PackageDependencyCycle;
        try self.visiting.put(a, package.name, {});
        defer _ = self.visiting.remove(package.name);

        const edges = try a.alloc(Catalog.Requirement, metadata.requires.len);
        for (metadata.requires, 0..) |requirement, i| {
            if (requirement.source.len == 0) {
                try self.visitGitHub(requirement, depth + 1);
            } else if (std.mem.startsWith(u8, requirement.source, "./") or std.mem.startsWith(u8, requirement.source, "../")) {
                // Remote manifests cannot select a path on the consumer's machine.
                const directory = package.local_path orelse return error.RemoteLocalDependencyUnsupported;
                const path = try std.fs.path.join(a, &.{ directory, requirement.source });
                _ = try self.visit(path, true, depth + 1, requirement);
            } else {
                _ = try self.visit(requirement.source, false, depth + 1, requirement);
            }
            edges[i] = .{ .name = requirement.name, .version = requirement.version };
        }
        package.dependencies = edges;
        package = try pinExternalDependencies(a, io, package, bytes);
        if (package.kind == .native_plugin) package.artifact_revision = try nativeArtifactRevision(a, io, package, self.lock.sdk_revision);
        try self.record(package, bytes);
        return package;
    }
};

pub const AuthorPlan = struct {
    lock: @import("catalog.zig").Lock,
    root: OfficialPackageInfo,
    selected: []const OfficialPackageInfo,
};

/// Resolve with the same planner used by managed games, but do not mutate the
/// author's manifest, aliases or lock. Source acquisition may populate caches.
pub fn planAuthorDependency(a: std.mem.Allocator, io: std.Io, before: @import("catalog.zig").Lock, spec: []const u8) !AuthorPlan {
    const catalog = @import("catalog.zig");
    var planner: ManagedPlanner = .{ .a = a, .io = io, .lock = before };
    const local = std.mem.startsWith(u8, spec, "./") or std.mem.startsWith(u8, spec, "../") or std.fs.path.isAbsolute(spec);
    const git = !local and (std.mem.indexOfScalar(u8, spec, '/') != null or std.mem.startsWith(u8, spec, "https://"));
    const root: OfficialPackageInfo = if (local or git)
        try planner.visit(spec, local, 0, null)
    else
        try planner.visitOfficial(spec, 0, null);
    return .{ .lock = try catalog.markDirect(a, planner.lock, root.name), .root = root, .selected = planner.selected.items };
}

pub fn installAuthorAliases(a: std.mem.Allocator, io: std.Io, before: @import("catalog.zig").Lock, plan: []const OfficialPackageInfo) !void {
    const zon = try snapshotZon(a, io) orelse return error.ZigProjectRequired;
    try checkManagedAliases(a, zon, before, plan);
    try installPlanForLock(a, io, plan, before);
}

fn installManagedSource(allocator: std.mem.Allocator, io: std.Io, spec: []const u8, local: bool) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = @import("catalog.zig");
    const composer = @import("composer.zig");
    const before = try catalog.readLock(a, io);
    var planner: ManagedPlanner = .{ .a = a, .io = io, .lock = before };
    const root = try planner.visit(spec, local, 0, null);
    const after = try catalog.markDirect(a, planner.lock, root.name);
    const generated = try composer.renderLockForProject(a, io, after);
    const original_zon = try snapshotZon(a, io) orelse return error.ZigProjectRequired;
    try checkManagedAliases(a, original_zon, before, planner.selected.items);
    errdefer restoreZonOnFailure(io, original_zon);
    try installPlanForLock(a, io, planner.selected.items, before);
    try catalog.writeLock(a, io, after);
    composer.writeGenerated(io, generated) catch |err| {
        std.debug.print("Package installed; composition will regenerate on next run ({s}).\n", .{@errorName(err)});
    };
}

/// Reject accidental overwrites of user-owned Zig aliases, including the SDK alias.
/// Managed operations may replace only aliases already owned by their prior lock.
fn checkManagedAliases(allocator: std.mem.Allocator, source: []const u8, before: @import("catalog.zig").Lock, plan: []const OfficialPackageInfo) !void {
    const commands = @import("plugin_commands.zig");
    for (plan) |package| {
        if (package.kind == .native_plugin) continue;
        if (std.mem.eql(u8, package.module, "zengy")) return error.ReservedPackageModule;
        var owned = false;
        for (before.packages) |entry| {
            if (std.mem.eql(u8, entry.name, package.name) and std.mem.eql(u8, entry.module, package.module)) owned = true;
        }
        if (!owned and try commands.hasDependency(allocator, source, package.module)) return error.PackageModuleConflict;
        for (package.external_dependencies) |external| if (std.mem.eql(u8, package.module, external.name)) return error.PackageAliasConflict;
    }
    for (plan) |package| {
        for (package.external_dependencies) |external| {
            if (!(try commands.hasDependency(allocator, source, external.name))) continue;
            var managed = false;
            for (before.packages) |previous| {
                for (previous.external_dependencies) |pin| {
                    if (std.mem.eql(u8, pin.name, external.name)) managed = true;
                }
            }
            if (!managed) return error.ExternalDependencyAliasConflict;
        }
    }
}

fn externalAliasUsed(lock: @import("catalog.zig").Lock, name: []const u8) bool {
    for (lock.packages) |entry| for (entry.external_dependencies) |pin| {
        if (std.mem.eql(u8, pin.name, name)) return true;
    };
    return false;
}

fn declarationMatchesExternalPin(allocator: std.mem.Allocator, declaration: []const u8, pin: @import("catalog.zig").ExternalDependency) !bool {
    const url_field = try std.fmt.allocPrint(allocator, ".url = \"{s}\"", .{pin.url});
    defer allocator.free(url_field);
    const hash_field = try std.fmt.allocPrint(allocator, ".hash = \"{s}\"", .{pin.zig_hash});
    defer allocator.free(hash_field);
    return std.mem.indexOf(u8, declaration, url_field) != null and std.mem.indexOf(u8, declaration, hash_field) != null;
}

/// Remove package-owned external aliases only after the new graph proves no
/// remaining package uses them. Preserve a declaration changed by the user.
/// Removes pins that no remaining package uses. Returns `source` itself when nothing changes, otherwise an
/// allocation from `allocator`; pass an arena unless the caller can free both shapes.
pub fn pruneExternalAliases(allocator: std.mem.Allocator, source: []const u8, before: @import("catalog.zig").Lock, after: @import("catalog.zig").Lock) ![]const u8 {
    const commands = @import("plugin_commands.zig");
    var updated = source;
    for (before.packages) |entry| for (entry.external_dependencies) |pin| {
        if (externalAliasUsed(after, pin.name)) continue;
        if (!(try commands.hasDependency(allocator, updated, pin.name))) continue;
        const declaration = try commands.dependencyDeclaration(allocator, updated, pin.name);
        if (!try declarationMatchesExternalPin(allocator, declaration, pin)) continue;
        updated = try commands.removeDependencyField(allocator, updated, pin.name);
    };
    return updated;
}

fn snapshotZon(allocator: std.mem.Allocator, io: std.Io) !?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", allocator, .limited(2 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
}

fn restoreZonOnFailure(io: std.Io, snapshot: ?[]const u8) void {
    if (snapshot) |source| @import("plugin_commands.zig").writeZonAtomically(io, "build.zig.zon", source) catch |err| {
        std.debug.print("Failed to restore build.zig.zon: {s}. Restore it from version control before retrying.\n", .{@errorName(err)});
    };
}

pub fn installOfficialPackage(allocator: std.mem.Allocator, io: std.Io, name: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const catalog = @import("catalog.zig");
    const locked = try catalog.readLock(arena.allocator(), io);
    var planner: ManagedPlanner = .{ .a = arena.allocator(), .io = io, .lock = locked };
    _ = try planner.visitOfficial(name, 0, null);
    const plan = planner.selected.items;
    const managed = (try @import("project.zig").managedProfile(allocator, io)) != null;
    if (managed) for (plan) |*pkg| {
        if (pkg.kind == .native_plugin) pkg.artifact_revision = try nativeArtifactRevision(arena.allocator(), io, pkg.*, locked.sdk_revision);
    };
    var updated_lock = try catalog.markDirect(arena.allocator(), try catalog.mergeLock(arena.allocator(), locked, plan), plan[plan.len - 1].name);
    // Check the complete graph before modifying the project or executing package build scripts.
    for (plan) |pkg| {
        if (pkg.kind != .native_plugin and !cwdFileExists(io, "build.zig.zon")) {
            std.debug.print("'{s}' is a Zig source module and requires a Zig project.\n", .{pkg.name});
            return error.ZigProjectRequired;
        }
        try verifyPackageArchive(allocator, io, pkg);
    }
    var generated: ?@import("composer.zig").Generated = null;
    if (managed) {
        const entries = try arena.allocator().dupe(catalog.LockEntry, updated_lock.packages);
        for (entries) |*entry| {
            if (entry.integration_manifest.len != 0) continue;
            for (plan) |pkg| {
                if (std.mem.eql(u8, entry.name, pkg.name)) {
                    entry.integration_manifest = try integrationManifest(arena.allocator(), io, pkg);
                    break;
                }
            }
        }
        updated_lock.packages = entries;
        generated = try @import("composer.zig").renderLockForProject(arena.allocator(), io, updated_lock);
    }
    const original_zon = try snapshotZon(arena.allocator(), io);
    if (managed) try checkManagedAliases(arena.allocator(), original_zon orelse return error.ZigProjectRequired, locked, plan);
    errdefer restoreZonOnFailure(io, original_zon);
    try installPlanForLock(arena.allocator(), io, plan, locked);
    // Persist source pins only after every package in this request installed successfully.
    try catalog.writeLock(arena.allocator(), io, updated_lock);
    if (generated) |files| @import("composer.zig").writeGenerated(io, files) catch |err| {
        std.debug.print("Package installed; composition will regenerate on next run ({s}).\n", .{@errorName(err)});
    };
}

fn installPlan(allocator: std.mem.Allocator, io: std.Io, plan: []const OfficialPackageInfo) !void {
    for (plan) |pkg| {
        if (pkg.local_path != null) {
            if (pkg.kind == .native_plugin) try installNativeLocal(allocator, io, pkg, true) else try installLocalAlias(allocator, io, pkg);
            continue;
        }
        switch (pkg.kind) {
            .native_plugin => try installNativeOfficial(allocator, io, pkg),
            .zig_module, .runtime_provider => {
                const save_flag = try std.fmt.allocPrint(allocator, "--save-exact={s}", .{pkg.module});
                defer allocator.free(save_flag);
                try runArgv(allocator, io, &.{ "zig", "fetch", save_flag, pkg.url });
                if (pkg.local_path == null) {
                    const manifest_bytes = try integrationManifest(allocator, io, pkg);
                    defer allocator.free(manifest_bytes);
                    const metadata = try pkg_manifest.parse(allocator, manifest_bytes);
                    if (metadata.dependencies.len != 0 or metadata.installs.len != 0) {
                        const source_dir = try materializePackageSource(allocator, io, pkg);
                        defer allocator.free(source_dir);
                        try provisionPackageDirWithPins(allocator, io, source_dir, pkg.external_dependencies);
                    }
                }
                if ((try @import("project.zig").managedProfile(allocator, io)) != null) {
                    std.debug.print("Added pinned dependency '{s}' ({s}). Managed composition registers it automatically.\n", .{ pkg.name, pkg.version });
                } else {
                    std.debug.print("Added pinned dependency '{s}' ({s}). Import and register it in your project composition.\n", .{ pkg.name, pkg.version });
                }
            },
        }
    }
}

fn installPlanForLock(allocator: std.mem.Allocator, io: std.Io, plan: []const OfficialPackageInfo, lock: @import("catalog.zig").Lock) !void {
    const previous = g_fork_path;
    defer g_fork_path = previous;
    if (lock.sdk_source_path.len != 0) {
        if (lock.sdk_revision.len == 0) return error.InvalidSdkBinding;
        const cwd = std.Io.Dir.cwd();
        const sdk_path = try cwd.realPathFileAlloc(io, lock.sdk_source_path, allocator);
        const head = try std.process.run(allocator, io, .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .cwd = .{ .path = sdk_path } });
        defer allocator.free(head.stdout);
        defer allocator.free(head.stderr);
        switch (head.term) {
            .exited => |code| if (code != 0 or !std.mem.eql(u8, std.mem.trim(u8, head.stdout, " \r\n\t"), lock.sdk_revision)) return error.SdkCheckoutChanged,
            else => return error.SdkCheckoutChanged,
        }
        const status = try std.process.run(allocator, io, .{ .argv = &.{ "git", "status", "--porcelain", "--untracked-files=all" }, .cwd = .{ .path = sdk_path } });
        defer allocator.free(status.stdout);
        defer allocator.free(status.stderr);
        switch (status.term) {
            .exited => |code| if (code != 0 or status.stdout.len != 0) return error.SdkCheckoutChanged,
            else => return error.SdkCheckoutChanged,
        }
        g_fork_path = sdk_path;
    }
    try installPlan(allocator, io, plan);
}

pub fn restoreLocked(allocator: std.mem.Allocator, io: std.Io) !void {
    const catalog = @import("catalog.zig");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lock = try catalog.readLock(a, io);
    const managed = (try @import("project.zig").managedProfile(allocator, io)) != null;
    const managed_author = @import("package_dependencies.zig").isManaged(io);
    const entries = try a.dupe(catalog.LockEntry, lock.packages);
    var plan: std.ArrayList(OfficialPackageInfo) = .empty;
    for (entries) |*entry| {
        var package = try catalog.packageFromLock(a, entry.*);
        if (package.local_path == null) try verifyPackageArchive(allocator, io, package);
        if (managed or managed_author) {
            const source = if (package.local_path) |path|
                try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ path, "zengy.toml" }), a, .limited(1024 * 1024))
            else
                try integrationManifest(a, io, package);
            if (entry.integration_manifest.len != 0 and !std.mem.eql(u8, source, entry.integration_manifest)) return error.PackageIntegrationChanged;
            entry.integration_manifest = source;
            const pinned = try pinExternalDependencies(a, io, package, source);
            if (entry.external_dependencies.len == 0) {
                // Migrate older lock entries from the package's immutable manifest snapshot.
                entry.external_dependencies = pinned.external_dependencies;
                package.external_dependencies = pinned.external_dependencies;
            } else if (!catalog.sameExternalDependencyPins(entry.external_dependencies, pinned.external_dependencies)) {
                return error.PackageExternalDependencyChanged;
            }
        }
        try plan.append(a, package);
    }
    lock.packages = entries;
    const generated = if (managed) try @import("composer.zig").renderLockForProject(a, io, lock) else null;
    const original_zon = try snapshotZon(a, io);
    errdefer restoreZonOnFailure(io, original_zon);
    try installPlanForLock(allocator, io, plan.items, lock);
    if (entries.len != 0) try catalog.writeLock(a, io, lock);
    if (generated) |files| @import("composer.zig").writeGenerated(io, files) catch |err| {
        std.debug.print("Packages restored; composition will regenerate on next run ({s}).\n", .{@errorName(err)});
    };
}

/// Deactivate native package receipts removed from the selected lock while keeping cached revisions.
pub fn deactivateRemovedNative(allocator: std.mem.Allocator, io: std.Io, before: @import("catalog.zig").Lock, after: @import("catalog.zig").Lock) !void {
    for (before.packages) |entry| {
        if (entry.kind != .native_plugin) continue;
        var retained = false;
        for (after.packages) |remaining| if (std.mem.eql(u8, entry.name, remaining.name)) {
            retained = true;
        };
        if (retained) continue;
        const root_path = try std.fmt.allocPrint(allocator, ".zengy/plugins/{s}", .{entry.name});
        defer allocator.free(root_path);
        var root = std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer root.close(io);
        var walker = try root.walk(allocator);
        defer walker.deinit();
        var receipts: std.ArrayList([]const u8) = .empty;
        while (try walker.next(io)) |item| {
            if (item.kind != .file or !std.mem.eql(u8, std.fs.path.basename(item.path), "entry.txt")) continue;
            try receipts.append(allocator, try std.fs.path.join(allocator, &.{ root_path, item.path }));
        }
        for (receipts.items) |receipt| {
            defer allocator.free(receipt);
            std.Io.Dir.cwd().deleteFile(io, receipt) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
        receipts.deinit(allocator);
    }
}

fn removeDroppedPackageHooks(a: std.mem.Allocator, before: @import("catalog.zig").Lock, after: @import("catalog.zig").Lock, build: []const u8) ![]const u8 {
    var updated = build;
    for (before.packages) |entry| {
        var retained = false;
        for (after.packages) |remaining| if (std.mem.eql(u8, entry.name, remaining.name)) {
            retained = true;
        };
        if (retained) continue;
        updated = try pkg_manifest.removeBlock(a, updated, entry.name);
    }
    return updated;
}

fn writeBuildAtomically(io: std.Io, source: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, "build.zig", .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, source);
    try file.replace(io);
}

pub fn removeOfficial(allocator: std.mem.Allocator, io: std.Io, name: []const u8) !void {
    if ((try @import("project.zig").managedProfile(allocator, io)) == null) return error.ManagedProjectRequired;
    const catalog = @import("catalog.zig");
    const commands = @import("plugin_commands.zig");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try catalog.readLock(a, io);
    const after = try catalog.removeRoot(a, before, name);
    const generated = try @import("composer.zig").renderLockForProject(a, io, after);
    const source = try std.Io.Dir.cwd().readFileAlloc(io, "game.toml", a, .limited(4 * 1024 * 1024));
    const manifest = try toml_format.TomlService.parseGameManifest(a, source);
    const original_zon = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", a, .limited(2 * 1024 * 1024));
    const original_build = std.Io.Dir.cwd().readFileAlloc(io, "build.zig", a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var updated_zon: []const u8 = original_zon;
    for (before.packages) |entry| {
        var retained = false;
        for (after.packages) |remaining| {
            if (std.mem.eql(u8, entry.name, remaining.name)) retained = true;
        }
        if (retained) continue;
        for (manifest.plugins) |explicit| {
            if (std.mem.eql(u8, entry.name, explicit)) return error.PackageStillSelectedInGameManifest;
        }
        if (entry.kind != .native_plugin) updated_zon = try commands.removeDependencyField(a, updated_zon, entry.module);
    }
    updated_zon = try pruneExternalAliases(a, updated_zon, before, after);
    // Publish the updated manifest once. Restore it if committing the lock fails.
    try commands.validateZon(a, updated_zon);
    const updated_build = if (original_build) |build| try removeDroppedPackageHooks(a, before, after, build) else null;
    try commands.writeZonAtomically(io, "build.zig.zon", updated_zon);
    errdefer commands.writeZonAtomically(io, "build.zig.zon", original_zon) catch {};
    if (updated_build) |build| if (!std.mem.eql(u8, original_build.?, build)) {
        try writeBuildAtomically(io, build);
        errdefer writeBuildAtomically(io, original_build.?) catch {};
    };
    try catalog.writeLock(a, io, after);
    try deactivateRemovedNative(a, io, before, after);
    // The lock is now authoritative; run regenerates this cache if writing fails.
    @import("composer.zig").writeGenerated(io, generated) catch |err| {
        std.debug.print("Package removed; regenerate composition on next run ({s}).\n", .{@errorName(err)});
    };
    std.debug.print("Removed '{s}' and unneeded dependencies. Cached artifacts are retained but not activated.\n", .{name});
}

/// Update a direct community root from an explicit new tag/commit.
/// The CLI holds the project operation lock and metadata journal throughout.
pub fn updateCommunity(allocator: std.mem.Allocator, io: std.Io, name: []const u8, spec: []const u8) !void {
    if ((try @import("project.zig").managedProfile(allocator, io)) == null) return error.ManagedProjectRequired;
    const catalog = @import("catalog.zig");
    const sources = @import("community_source.zig");
    const composer = @import("composer.zig");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try catalog.readLock(a, io);
    const previous = for (before.packages) |entry| {
        if (std.mem.eql(u8, entry.name, name)) break entry;
    } else return error.PackageNotInstalled;
    const repository = previous.repository orelse if (previous.local_path == null)
        try std.fmt.allocPrint(a, "https://github.com/zengyengine/{s}", .{previous.name})
    else
        return error.CommunityUpdateRequiresGitPackage;
    if (!previous.direct) return error.PackageStillRequired;
    const source = try sources.parse(a, spec);
    if (!std.mem.eql(u8, repository, source.repository)) return error.CommunityUpdateRepositoryMismatch;
    const selected_commit = try sources.resolveCommit(a, io, source);
    if (std.mem.eql(u8, previous.commit, selected_commit)) {
        std.debug.print("Community package '{s}' is already pinned to {s}.\n", .{ name, selected_commit });
        return;
    }
    // Resolve a mutable tag exactly once and pass only the immutable commit
    // to the dependency planner. An unchanged pin must not remove a shared root.
    const pinned_spec = try std.fmt.allocPrint(a, "{s}@{s}", .{ repository, selected_commit });
    const retained = try catalog.removeRoot(a, before, name);
    var planner: ManagedPlanner = .{ .a = a, .io = io, .lock = retained };
    const root = try planner.visit(pinned_spec, false, 0, null);
    if (!std.mem.eql(u8, root.name, name)) return error.CommunityUpdateNameMismatch;
    var after = try catalog.replaceDirectRoot(a, before, name, planner.selected.items);
    const entries = try a.dupe(catalog.LockEntry, after.packages);
    for (entries) |*entry| {
        for (planner.lock.packages) |resolved| if (std.mem.eql(u8, entry.name, resolved.name)) {
            entry.integration_manifest = resolved.integration_manifest;
            break;
        };
    }
    after.packages = entries;
    const generated = try composer.renderLockForProject(a, io, after);
    // Preflight completed without changing managed metadata. Remove the old root
    // using the existing shared-dependency logic. The outer journal restores
    // the old lock and aliases if any following installation fails.
    try removeOfficial(a, io, name);
    const zon = try snapshotZon(a, io) orelse return error.ZigProjectRequired;
    try checkManagedAliases(a, zon, retained, planner.selected.items);
    try installPlanForLock(a, io, planner.selected.items, retained);
    try catalog.writeLock(a, io, after);
    try composer.writeGenerated(io, generated);
    std.debug.print("Updated community package '{s}' to {s} ({s}).\n", .{ name, root.version, root.commit });
}

/// Update one direct root while retaining the exact pins of all other roots.
pub fn updateOfficial(allocator: std.mem.Allocator, io: std.Io, spec: []const u8) !void {
    if ((try @import("project.zig").managedProfile(allocator, io)) == null) return error.ManagedProjectRequired;
    const catalog = @import("catalog.zig");
    const commands = @import("plugin_commands.zig");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = if (std.mem.indexOfScalar(u8, spec, '@')) |at| spec[0..at] else spec;
    const before = try catalog.readLock(a, io);
    for (before.packages) |entry| {
        if (std.mem.eql(u8, entry.name, name) and (entry.repository != null or entry.local_path != null)) return error.CommunityUpdateRequiresExplicitSource;
    }
    const retained = try catalog.removeRoot(a, before, name);
    var planner: ManagedPlanner = .{ .a = a, .io = io, .lock = retained };
    _ = try planner.visitOfficial(spec, 0, null);
    const plan = planner.selected.items;
    var after = try catalog.markDirect(a, try catalog.mergeLock(a, retained, plan), name);
    const entries = try a.dupe(catalog.LockEntry, after.packages);
    for (plan) |package| try verifyPackageArchive(allocator, io, package);
    for (entries) |*entry| {
        if (entry.integration_manifest.len != 0) continue;
        for (plan) |package| {
            if (std.mem.eql(u8, package.name, entry.name)) {
                entry.integration_manifest = try integrationManifest(a, io, package);
                break;
            }
        }
    }
    after.packages = entries;
    const generated = try @import("composer.zig").renderLockForProject(a, io, after);
    const source = try std.Io.Dir.cwd().readFileAlloc(io, "game.toml", a, .limited(4 * 1024 * 1024));
    const manifest = try toml_format.TomlService.parseGameManifest(a, source);
    const original_zon = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", a, .limited(2 * 1024 * 1024));
    const original_build = std.Io.Dir.cwd().readFileAlloc(io, "build.zig", a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    try checkManagedAliases(a, original_zon, before, plan);
    var updated_zon: []const u8 = original_zon;
    for (before.packages) |previous| {
        var same_module = false;
        var same_revision = false;
        for (after.packages) |next| {
            if (!std.mem.eql(u8, next.name, previous.name)) continue;
            same_module = next.kind != .native_plugin and std.mem.eql(u8, next.module, previous.module);
            same_revision = std.mem.eql(u8, next.commit, previous.commit);
        }
        if (!same_revision) {
            for (manifest.plugins) |explicit| {
                if (std.mem.eql(u8, previous.name, explicit)) return error.PackageStillSelectedInGameManifest;
            }
        }
        if (previous.kind != .native_plugin and !same_module) updated_zon = try commands.removeDependencyField(a, updated_zon, previous.module);
    }
    updated_zon = try pruneExternalAliases(a, updated_zon, before, after);
    try commands.validateZon(a, updated_zon);
    const updated_build = if (original_build) |build| try removeDroppedPackageHooks(a, before, after, build) else null;
    try commands.writeZonAtomically(io, "build.zig.zon", updated_zon);
    errdefer commands.writeZonAtomically(io, "build.zig.zon", original_zon) catch {};
    if (updated_build) |build| if (!std.mem.eql(u8, original_build.?, build)) {
        try writeBuildAtomically(io, build);
        errdefer writeBuildAtomically(io, original_build.?) catch {};
    };
    try installPlanForLock(allocator, io, plan, before);
    try catalog.writeLock(a, io, after);
    @import("composer.zig").writeGenerated(io, generated) catch |err| {
        std.debug.print("Package updated; composition will regenerate on next run ({s}).\n", .{@errorName(err)});
    };
    std.debug.print("Updated '{s}' with unrelated roots pinned.\n", .{name});
}

/// Runs the install flow declared by `<dir>/zengy.toml` (if any) inside the user's project:
/// `zig fetch --save` for each dependency of this platform, then a marker-delimited hook block
/// in `build.zig` (inserted after `// zengy:install-hooks`). Packages without a manifest are skipped.
/// Projects without `build.zig.zon` (plain `game.toml` projects) skip this: `zengy-runtime` ships
/// its runtime libraries.
pub fn provisionPackageDir(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !void {
    return provisionPackageDirWithPins(allocator, io, dir, &.{});
}

fn provisionPackageDirWithPins(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, pins: []const @import("catalog.zig").ExternalDependency) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const manifest_path = try std.fmt.allocPrint(arena, "{s}/zengy.toml", .{dir});
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, arena, .limited(256 * 1024)) catch return;

    const manifest = pkg_manifest.parse(arena, bytes) catch |err| {
        std.debug.print("[zengy] Invalid {s}: {s}. Skipping package provisioning.\n", .{ manifest_path, @errorName(err) });
        return error.InvalidPackageManifest;
    };
    const pkg_name = if (manifest.name.len != 0) manifest.name else std.fs.path.basename(dir);
    const managed_game = (try @import("project.zig").managedProfile(allocator, io)) != null;

    if (manifest.installs.len == 0 and !managed_game and cwdFileExists(io, "build.zig")) {
        const build = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig", arena, .limited(4 * 1024 * 1024));
        const without_block = try pkg_manifest.removeBlock(arena, build, pkg_name);
        if (!std.mem.eql(u8, build, without_block)) try writeBuildAtomically(io, without_block);
    }
    if (manifest.dependencies.len == 0 and manifest.installs.len == 0) return;

    if (!cwdFileExists(io, "build.zig.zon")) {
        std.debug.print("[zengy] '{s}': no build.zig.zon here (game.toml project); runtime libraries come with zengy-runtime.\n", .{pkg_name});
        return;
    }

    // Managed game builds are generated from the package lock by composer.zig.
    // Their external runtime install steps are generated there, so do not edit
    // the managed build entrypoint or require a user-owned anchor.
    var original_build: ?[]u8 = null;
    var updated_build: ?[]const u8 = null;
    var has_host_install = false;
    for (manifest.installs) |item| if (pkg_manifest.platformMatches(item.platforms, pkg_manifest.host_platform)) {
        has_host_install = true;
    };
    if (has_host_install and !managed_game) {
        if (!cwdFileExists(io, "build.zig")) return error.ZigBuildFileRequiredForInstall;
        const block = try pkg_manifest.renderBlock(arena, pkg_name, manifest);
        original_build = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig", arena, .limited(4 * 1024 * 1024));
        updated_build = pkg_manifest.applyBlock(arena, original_build.?, pkg_name, block) catch |err| switch (err) {
            error.NoAnchor => {
                std.debug.print("[zengy] '{s}' needs the '{s}' anchor in build.zig before fetching external dependencies.\n", .{ pkg_name, pkg_manifest.ANCHOR });
                return error.NoAnchor;
            },
            else => return err,
        };
    }

    for (manifest.dependencies) |d| {
        if (!pkg_manifest.platformMatches(d.platforms, pkg_manifest.host_platform)) continue;
        var expected_hash: ?[]const u8 = null;
        for (pins) |pin| {
            if (std.mem.eql(u8, pin.name, d.name) and std.mem.eql(u8, pin.url, d.url)) {
                expected_hash = pin.zig_hash;
                break;
            }
        }
        if (pins.len != 0 and expected_hash == null) return error.PackageExternalDependencyChanged;
        if (expected_hash) |expected| {
            const actual = try fetchArchiveHash(arena, io, d.url);
            if (!std.mem.eql(u8, actual, expected)) return error.PackageExternalDependencyHashMismatch;
        }
        std.debug.print("[zengy] Fetching '{s}' for '{s}' (hash verified by zig)...\n", .{ d.name, pkg_name });
        const save_flag = try std.fmt.allocPrint(arena, "--save={s}", .{d.name});
        try runArgv(allocator, io, &.{ "zig", "fetch", save_flag, d.url });
        if (expected_hash) |expected| {
            const actual = try fetchArchiveHash(arena, io, d.url);
            if (!std.mem.eql(u8, actual, expected)) return error.PackageExternalDependencyHashMismatch;
        }
    }

    if (updated_build) |updated| if (!std.mem.eql(u8, original_build.?, updated)) {
        try writeFileRelative(io, "build.zig", updated);
        std.debug.print("[zengy] Updated build.zig hooks for '{s}' (zig-out/bin install of runtime files).\n", .{pkg_name});
    };
}

/// Runs `argv` inside `cwd` without a shell (no quoting or path-separator pitfalls) and echoes its output.
/// Optional local zengy checkout (`--fork=<path>` or `ZENGY_FORK`) forwarded to plugin builds.
pub var g_fork_path: ?[]const u8 = null;

pub fn isPluginLib(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".dll") or std.mem.endsWith(u8, name, ".so") or std.mem.endsWith(u8, name, ".dylib");
}

/// Copies shared libraries found under `src_dir` into `./.zengy/plugins/` (created on demand).
fn copyPluginLibsTo(allocator: std.mem.Allocator, io: std.Io, src_dir: []const u8, recursive: bool, destination: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, destination);
    var plugins = try std.Io.Dir.cwd().openDir(io, destination, .{});
    defer plugins.close(io);
    var src = std.Io.Dir.cwd().openDir(io, src_dir, .{ .iterate = true }) catch return error.PluginBuildOutputMissing;
    defer src.close(io);

    var walker = try src.walk(allocator);
    defer walker.deinit();
    var copied: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !isPluginLib(entry.basename)) continue;
        if (!recursive and std.mem.indexOfAny(u8, entry.path, "/\\") != null) continue;
        try entry.dir.copyFile(entry.basename, plugins, entry.basename, io, .{});
        std.debug.print("[zengy] Copied {s} -> {s}/\n", .{ entry.basename, destination });
        copied += 1;
    }
    if (copied == 0) {
        std.debug.print("[zengy] No shared library (.dll/.so/.dylib) found under '{s}'.\n", .{src_dir});
        return error.PluginBuildOutputMissing;
    }
}

fn compileAndInstallPluginDirTo(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8, label: []const u8, destination: []const u8) !void {
    const has_cargo = fileExists(allocator, io, dir_path, "Cargo.toml");
    const has_zig = fileExists(allocator, io, dir_path, "build.zig");

    if (has_cargo) {
        const cargo_ok = hasCommand(allocator, io, if (builtin.os.tag == .windows) "where cargo >nul 2>nul && where rustc >nul 2>nul" else "command -v cargo >/dev/null 2>&1 && command -v rustc >/dev/null 2>&1");
        if (!cargo_ok) {
            std.debug.print("[zengy] Error: plugin '{s}' requires Rust ('cargo' and 'rustc' not found in PATH).\n", .{label});
            std.debug.print("[zengy] Install Rust from https://rustup.rs and run the command again.\n", .{});
            return error.MissingRustToolchain;
        }
        std.debug.print("[zengy] Building Rust dependency for '{s}' (cargo build --release)...\n", .{label});
        try runArgvIn(allocator, io, &.{ "cargo", "build", "--release" }, dir_path);
    }

    if (has_zig) {
        std.debug.print("[zengy] Building plugin '{s}' locally with zig...\n", .{label});
        if (g_fork_path) |fork| {
            // Zig's fork resolver rejects nested local dependencies in this SDK.
            // Override only the package's direct SDK dependency with a relative path.
            try @import("plugin_commands.zig").buildWithLocalSdk(allocator, io, dir_path, fork);
        } else {
            try runArgvIn(allocator, io, &.{ "zig", "build", "-Doptimize=ReleaseSafe" }, dir_path);
        }
        const out_dir = try std.fmt.allocPrint(allocator, "{s}/zig-out", .{dir_path});
        defer allocator.free(out_dir);
        try copyPluginLibsTo(allocator, io, out_dir, true, destination);
    } else if (has_cargo) {
        const out_dir = try std.fmt.allocPrint(allocator, "{s}/target/release", .{dir_path});
        defer allocator.free(out_dir);
        try copyPluginLibsTo(allocator, io, out_dir, false, destination);
    } else {
        std.debug.print("[zengy] Error: plugin '{s}' has neither build.zig nor Cargo.toml.\n", .{label});
        return error.InvalidPluginDirectory;
    }

    std.debug.print("[zengy] Installed compiled plugin '{s}' into {s}/\n", .{ label, destination });
}

/// Community/local package flow: compile it when it has build files, then run its `zengy.toml` install flow.
/// A package that only declares a `zengy.toml` (nothing to compile) is valid.
pub fn installPluginDirAndProvision(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8, label: []const u8) !void {
    const has_build = fileExists(allocator, io, dir_path, "build.zig") or fileExists(allocator, io, dir_path, "Cargo.toml");
    const has_manifest = fileExists(allocator, io, dir_path, "zengy.toml");
    if (has_build or !has_manifest) try compileAndInstallPluginDirTo(allocator, io, dir_path, label, ".zengy/plugins");
    try provisionPackageDirWithPins(allocator, io, dir_path, &.{});
}

pub fn installPluginSpec(allocator: std.mem.Allocator, io: std.Io, spec: []const u8) !void {
    if (std.mem.eql(u8, spec, "scene") or std.mem.eql(u8, spec, "physics")) {
        std.debug.print("[zengy] '{s}' is a built-in engine contract.\n", .{spec});
        return;
    }

    // 1. Local directory path (e.g. ./my-plugin or ../my-plugin)
    if (std.mem.startsWith(u8, spec, "./") or std.mem.startsWith(u8, spec, "../") or std.mem.startsWith(u8, spec, ".\\") or std.mem.startsWith(u8, spec, "..\\") or std.fs.path.isAbsolute(spec)) {
        if ((try @import("project.zig").managedProfile(allocator, io)) != null) {
            try installLocalManaged(allocator, io, spec);
            return;
        }
        try installPluginDirAndProvision(allocator, io, spec, spec);
        return;
    }

    // 2. GitHub URL or owner/repo[@tag]
    const is_url = std.mem.startsWith(u8, spec, "https://") or std.mem.startsWith(u8, spec, "http://");
    const has_slash = std.mem.indexOfScalar(u8, spec, '/') != null;
    if (is_url or has_slash) {
        if ((try @import("project.zig").managedProfile(allocator, io)) != null) {
            try installCommunity(allocator, io, spec);
            return;
        }
        var repo_part = spec;
        var tag: ?[]const u8 = null;
        if (std.mem.lastIndexOfScalar(u8, spec, '@')) |at_idx| {
            repo_part = spec[0..at_idx];
            tag = spec[at_idx + 1 ..];
        }
        const clone_url = if (is_url)
            try allocator.dupe(u8, repo_part)
        else
            try std.fmt.allocPrint(allocator, "https://github.com/{s}.git", .{repo_part});
        defer allocator.free(clone_url);

        const last_slash = std.mem.lastIndexOfScalar(u8, repo_part, '/') orelse 0;
        var repo_name = if (last_slash + 1 < repo_part.len) repo_part[last_slash + 1 ..] else "plugin";
        if (std.mem.endsWith(u8, repo_name, ".git")) repo_name = repo_name[0 .. repo_name.len - 4];

        const cache_dir = try std.fmt.allocPrint(allocator, ".zengy/cache/{s}", .{repo_name});
        defer allocator.free(cache_dir);

        const branch_flag = if (tag) |t|
            try std.fmt.allocPrint(allocator, "--branch \"{s}\" ", .{t})
        else
            try allocator.dupe(u8, "");
        defer allocator.free(branch_flag);

        const clone_cmd = if (builtin.os.tag == .windows)
            try std.fmt.allocPrint(
                allocator,
                "mkdir .zengy\\cache 2>nul & if not exist \"{s}\" (git clone --depth 1 {s}\"{s}\" \"{s}\") else (git -C \"{s}\" pull --ff-only)",
                .{ cache_dir, branch_flag, clone_url, cache_dir, cache_dir },
            )
        else
            try std.fmt.allocPrint(
                allocator,
                "mkdir -p .zengy/cache && if [ ! -d \"{s}\" ]; then git clone --depth 1 {s}\"{s}\" \"{s}\"; else git -C \"{s}\" pull --ff-only || true; fi",
                .{ cache_dir, branch_flag, clone_url, cache_dir, cache_dir },
            );
        defer allocator.free(clone_cmd);
        try runShell(allocator, io, clone_cmd);
        try installPluginDirAndProvision(allocator, io, cache_dir, repo_name);
        return;
    }

    // 3. Official packages resolve by the GitHub organization convention (zengyengine/<name>[@version]).
    try installOfficialPackage(allocator, io, spec);
}

const OfficialRequest = struct {
    /// `zengyengine/<name>@v<version>`, ready for `ManagedPlanner.visit`.
    source: []u8,
    /// Commit recorded by the lock for this name, when the package is already pinned.
    locked_commit: ?[]const u8 = null,
};

/// Applies lock pins to an official request. A locked name keeps its version; a request for a different
/// version fails explicitly instead of silently upgrading the pin.
fn officialRequest(allocator: std.mem.Allocator, io: std.Io, lock: @import("catalog.zig").Lock, spec: []const u8) !OfficialRequest {
    const at = std.mem.indexOfScalar(u8, spec, '@');
    const name = if (at) |index| spec[0..index] else spec;
    const requested: ?[]const u8 = if (at) |index| spec[index + 1 ..] else null;
    for (lock.packages) |entry| {
        if (!std.mem.eql(u8, entry.name, name)) continue;
        if (requested) |version| {
            if (!std.mem.eql(u8, version, entry.version)) return error.PackageLockConflict;
        }
        const pinned = try std.fmt.allocPrint(allocator, "{s}@{s}", .{ name, entry.version });
        defer allocator.free(pinned);
        return .{ .source = try githubOfficialSpec(allocator, io, pinned), .locked_commit = entry.commit };
    }
    return .{ .source = try githubOfficialSpec(allocator, io, spec) };
}

/// Maps `name` or `name@version` to `zengyengine/name@vVERSION`. Without a version, the newest stable
/// `vX.Y.Z` tag of the repository is used.
fn githubOfficialSpec(allocator: std.mem.Allocator, io: std.Io, spec: []const u8) ![]u8 {
    const Sources = @import("community_source.zig");
    const at = std.mem.indexOfScalar(u8, spec, '@');
    const name = if (at) |index| spec[0..index] else spec;
    const repository = try std.fmt.allocPrint(allocator, "https://github.com/zengyengine/{s}", .{name});
    defer allocator.free(repository);
    const tag = if (at) |index|
        try std.fmt.allocPrint(allocator, "v{s}", .{spec[index + 1 ..]})
    else
        try Sources.latestVersionTag(allocator, io, repository);
    defer allocator.free(tag);
    return std.fmt.allocPrint(allocator, "zengyengine/{s}@{s}", .{ name, tag });
}

pub fn installFromGameToml(allocator: std.mem.Allocator, io: std.Io) !void {
    const manifest_bytes = std.Io.Dir.cwd().readFileAlloc(io, "game.toml", allocator, .limited(4 * 1024 * 1024)) catch |err| {
        std.debug.print("[zengy] Could not read 'game.toml' in current directory: {}\n", .{err});
        return err;
    };
    defer allocator.free(manifest_bytes);

    var manifest = try toml_format.TomlService.parseGameManifest(allocator, manifest_bytes);
    defer manifest.deinit(allocator);

    try restoreLocked(allocator, io);

    if (manifest.plugins.len == 0) {
        std.debug.print("[zengy] No plugins listed in game.toml.\n", .{});
        return;
    }

    std.debug.print("[zengy] Installing {d} plugin(s) from game.toml...\n", .{manifest.plugins.len});
    for (manifest.plugins) |p| {
        // Explicit library paths are already-built artifacts, not package installation specs.
        if (isPluginLib(p)) {
            try std.Io.Dir.cwd().access(io, p, .{});
            continue;
        }
        try installPluginSpec(allocator, io, p);
    }
    std.debug.print("[zengy] All plugins installed.\n", .{});
}

test "external aliases are pruned only when no remaining lock package references them" {
    const catalog = @import("catalog.zig");
    const shared_pin: catalog.ExternalDependency = .{ .name = "shared_archive", .url = "https://example.com/shared.tar.gz", .zig_hash = "shared-artifact-content-hash-0123456789" };
    const stale_pin: catalog.ExternalDependency = .{ .name = "stale_archive", .url = "https://example.com/stale.tar.gz", .zig_hash = "stale-artifact-content-hash-0123456789" };
    const shared_package: catalog.LockEntry = .{ .name = "shared-provider", .version = "1.0.0", .module = "shared_provider", .kind = .zig_module, .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .zig_hash = "shared-provider-content-hash-0123456789", .external_dependencies = &.{shared_pin} };
    var removed_package = shared_package;
    removed_package.name = "removed-provider";
    removed_package.module = "removed_provider";
    removed_package.external_dependencies = &.{ stale_pin, shared_pin };
    const before: catalog.Lock = .{ .packages = &.{ shared_package, removed_package } };
    const after: catalog.Lock = .{ .packages = &.{shared_package} };
    const zon = ".{ .name = .game, .version = \"0.1.0\", .fingerprint = 0x1234, .dependencies = .{ .shared_archive = .{ .url = \"https://example.com/shared.tar.gz\", .hash = \"shared-artifact-content-hash-0123456789\" }, .stale_archive = .{ .url = \"https://example.com/stale.tar.gz\", .hash = \"stale-artifact-content-hash-0123456789\" }, }, }";
    const pruned = try pruneExternalAliases(std.testing.allocator, zon, before, after);
    defer std.testing.allocator.free(@constCast(pruned));
    try std.testing.expect(std.mem.indexOf(u8, pruned, ".shared_archive") != null);
    try std.testing.expect(std.mem.indexOf(u8, pruned, ".stale_archive") == null);
}

test "external alias pruning leaves a user-modified declaration untouched" {
    const catalog = @import("catalog.zig");
    const stale_pin: catalog.ExternalDependency = .{ .name = "archive_alias", .url = "https://example.com/old.tar.gz", .zig_hash = "old-artifact-content-hash-0123456789" };
    const old_package: catalog.LockEntry = .{ .name = "removed-provider", .version = "1.0.0", .module = "removed_provider", .kind = .zig_module, .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .zig_hash = "removed-provider-content-hash-0123456789", .external_dependencies = &.{stale_pin} };
    const before: catalog.Lock = .{ .packages = &.{old_package} };
    const zon = ".{ .name = .game, .version = \"0.1.0\", .fingerprint = 0x1234, .dependencies = .{ .archive_alias = .{ .url = \"https://example.com/user.tar.gz\", .hash = \"user-artifact-content-hash-0123456789\" }, }, }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const unchanged = try pruneExternalAliases(arena.allocator(), zon, before, .{});
    try std.testing.expectEqualStrings(zon, unchanged);
}

test "native source revisions are unique across SDK and package commits" {
    const a = std.testing.allocator;
    const package: OfficialPackageInfo = .{
        .name = "native-provider",
        .module = "native_provider",
        .summary = "",
        .repository = "https://github.com/zengyengine/native-provider",
        .kind = .native_plugin,
        .version = "1.0.0",
        .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .zig_hash = "native-provider-content-hash-0123456789",
    };
    const sdk_a = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const sdk_b = "cccccccccccccccccccccccccccccccccccccccc";
    const revision_a = try nativeArtifactRevision(a, std.testing.io, package, sdk_a);
    defer a.free(revision_a);
    const same_revision = try nativeArtifactRevision(a, std.testing.io, package, sdk_a);
    defer a.free(same_revision);
    try std.testing.expectEqualStrings(revision_a, same_revision);
    const other_sdk = try nativeArtifactRevision(a, std.testing.io, package, sdk_b);
    defer a.free(other_sdk);
    try std.testing.expect(!std.mem.eql(u8, revision_a, other_sdk));
    var other_package = package;
    other_package.commit = "dddddddddddddddddddddddddddddddddddddddd";
    const other_source = try nativeArtifactRevision(a, std.testing.io, other_package, sdk_a);
    defer a.free(other_source);
    try std.testing.expect(!std.mem.eql(u8, revision_a, other_source));
}

fn testOfficialPackage(version: []const u8) OfficialPackageInfo {
    return .{
        .name = "gameplay-tags",
        .module = "gameplay_tags",
        .summary = "",
        .repository = "https://github.com/zengyengine/gameplay-tags",
        .kind = .zig_module,
        .version = version,
        .commit = "d9e0eb97312d9c3fc6cf0466539203dc67b2c48f",
        .zig_hash = "gameplay_tags-0.1.0-cWqrsu_mAACms3bq0mvyb0HXHocfQAkPNtCJdxr0fque",
        .url = "https://github.com/zengyengine/gameplay-tags/archive/d9e0eb97312d9c3fc6cf0466539203dc67b2c48f.tar.gz",
    };
}

test "planner rejects two versions of one package and accepts the same one twice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var planner: ManagedPlanner = .{ .a = a, .io = std.testing.io, .lock = .{} };
    try planner.record(testOfficialPackage("0.1.0"), "");
    try std.testing.expectError(error.PackageVersionConflict, planner.record(testOfficialPackage("0.2.0"), ""));
    try planner.record(testOfficialPackage("0.1.0"), "");
    try std.testing.expectEqual(@as(usize, 1), planner.selected.items.len);
}

test "official requests keep a locked version and reject a different one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = @import("catalog.zig");
    const lock: catalog.Lock = .{ .packages = &.{.{
        .name = "gameplay-tags",
        .version = "0.1.0",
        .module = "gameplay_tags",
        .kind = .zig_module,
        .commit = "d9e0eb97312d9c3fc6cf0466539203dc67b2c48f",
        .zig_hash = "gameplay_tags-0.1.0-cWqrsu_mAACms3bq0mvyb0HXHocfQAkPNtCJdxr0fque",
    }} };
    const bare = try officialRequest(a, std.testing.io, lock, "gameplay-tags");
    try std.testing.expectEqualStrings("zengyengine/gameplay-tags@v0.1.0", bare.source);
    try std.testing.expectEqualStrings("d9e0eb97312d9c3fc6cf0466539203dc67b2c48f", bare.locked_commit.?);
    const same = try officialRequest(a, std.testing.io, lock, "gameplay-tags@0.1.0");
    try std.testing.expectEqualStrings("zengyengine/gameplay-tags@v0.1.0", same.source);
    try std.testing.expectError(error.PackageLockConflict, officialRequest(a, std.testing.io, lock, "gameplay-tags@0.2.0"));
}

const PlannerFixture = struct {
    repository: []const u8,
    reference: []const u8,
    commit: []const u8,
    manifest: []const u8,
};

const planner_commit_a = "1111111111111111111111111111111111111111";
const planner_commit_b1 = "2222222222222222222222222222222222222222";
const planner_commit_b2 = "3333333333333333333333333333333333333333";
const planner_commit_cycle_a = "4444444444444444444444444444444444444444";
const planner_commit_cycle_b = "5555555555555555555555555555555555555555";
const planner_commit_conflict_a = "6666666666666666666666666666666666666666";
const planner_commit_conflict_root = "7777777777777777777777777777777777777777";

const planner_commit_compat_01 = "8888888888888888888888888888888888888888";
const planner_commit_compat_02 = "9999999999999999999999999999999999999999";
const planner_commit_compat_03 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const planner_commit_future_01 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const planner_commit_future_02 = "cccccccccccccccccccccccccccccccccccccccc";

const planner_fixtures = [_]PlannerFixture{
    .{ .repository = "https://github.com/zengyengine/base", .reference = "v1.0.0", .commit = planner_commit_b1,
       .manifest = "name = \"base\"\nversion = \"1.0.0\"\nengine = \"0.4.0\"\n[integration]\nregistration = \"static\"\nmodule = \"base_mod\"\nentry = \"module\"\n" },
    .{ .repository = "https://github.com/zengyengine/base", .reference = "v2.0.0", .commit = planner_commit_b2,
       .manifest = "name = \"base\"\nversion = \"2.0.0\"\nengine = \"0.4.0\"\n[integration]\nregistration = \"static\"\nmodule = \"base_mod\"\nentry = \"module\"\n" },
    .{ .repository = "https://github.com/zengyengine/app", .reference = "v1.0.0", .commit = planner_commit_a,
       .manifest = "name = \"app\"\nversion = \"1.0.0\"\nengine = \"0.4.0\"\n[integration]\nregistration = \"static\"\nmodule = \"app_mod\"\nentry = \"module\"\n[[requires]]\nname = \"base\"\nversion = \"1.0.0\"\n" },
    .{ .repository = "https://github.com/zengyengine/cyc-a", .reference = "v1.0.0", .commit = planner_commit_cycle_a,
       .manifest = "name = \"cyc-a\"\nversion = \"1.0.0\"\nengine = \"0.4.0\"\n[integration]\nregistration = \"static\"\nmodule = \"cyc_a\"\nentry = \"module\"\n[[requires]]\nname = \"cyc-b\"\nversion = \"1.0.0\"\n" },
    .{ .repository = "https://github.com/zengyengine/cyc-b", .reference = "v1.0.0", .commit = planner_commit_cycle_b,
       .manifest = "name = \"cyc-b\"\nversion = \"1.0.0\"\nengine = \"0.4.0\"\n[integration]\nregistration = \"static\"\nmodule = \"cyc_b\"\nentry = \"module\"\n[[requires]]\nname = \"cyc-a\"\nversion = \"1.0.0\"\n" },
    .{ .repository = "https://github.com/zengyengine/conflict-a", .reference = "v1.0.0", .commit = planner_commit_conflict_a,
       .manifest = "name = \"conflict-a\"\nversion = \"1.0.0\"\nengine = \"0.4.0\"\n[integration]\nregistration = \"static\"\nmodule = \"conflict_a\"\nentry = \"module\"\n[[requires]]\nname = \"base\"\nversion = \"2.0.0\"\n" },
    .{ .repository = "https://github.com/zengyengine/conflict-root", .reference = "v1.0.0", .commit = planner_commit_conflict_root,
       .manifest = "name = \"conflict-root\"\nversion = \"1.0.0\"\nengine = \"0.4.0\"\n[integration]\nregistration = \"static\"\nmodule = \"conflict_root\"\nentry = \"module\"\n[[requires]]\nname = \"conflict-a\"\nversion = \"1.0.0\"\n[[requires]]\nname = \"base\"\nversion = \"1.0.0\"\n" },
    .{ .repository = "https://github.com/zengyengine/compat", .reference = "v0.1.0", .commit = planner_commit_compat_01,
       .manifest = "name = \"compat\"\nversion = \"0.1.0\"\nengine = \"^0.4.0\"\n[integration]\nregistration = \"static\"\nmodule = \"compat_mod\"\nentry = \"module\"\n" },
    .{ .repository = "https://github.com/zengyengine/compat", .reference = "v0.2.0", .commit = planner_commit_compat_02,
       .manifest = "name = \"compat\"\nversion = \"0.2.0\"\nengine = \"^0.4.0\"\n[integration]\nregistration = \"static\"\nmodule = \"compat_mod\"\nentry = \"module\"\n" },
    .{ .repository = "https://github.com/zengyengine/compat", .reference = "v0.3.0", .commit = planner_commit_compat_03,
       .manifest = "name = \"compat\"\nversion = \"0.3.0\"\nengine = \"^0.5.0\"\n[integration]\nregistration = \"static\"\nmodule = \"compat_mod\"\nentry = \"module\"\n" },
    .{ .repository = "https://github.com/zengyengine/future-only", .reference = "v0.1.0", .commit = planner_commit_future_01,
       .manifest = "name = \"future-only\"\nversion = \"0.1.0\"\nengine = \"^0.3.0\"\n[integration]\nregistration = \"static\"\nmodule = \"future_only\"\nentry = \"module\"\n" },
    .{ .repository = "https://github.com/zengyengine/future-only", .reference = "v0.2.0", .commit = planner_commit_future_02,
       .manifest = "name = \"future-only\"\nversion = \"0.2.0\"\nengine = \"^0.5.0\"\n[integration]\nregistration = \"static\"\nmodule = \"future_only\"\nentry = \"module\"\n" },
};

fn plannerFakeCommit(allocator: std.mem.Allocator, io: std.Io, source: @import("community_source.zig").Source) anyerror![]const u8 {
    _ = allocator;
    _ = io;
    for (planner_fixtures) |fixture| {
        if (std.mem.eql(u8, fixture.repository, source.repository) and std.mem.eql(u8, fixture.reference, source.reference)) return fixture.commit;
    }
    return error.CommunityTagNotFound;
}

fn plannerFakeVersionTags(allocator: std.mem.Allocator, io: std.Io, repository: []const u8) anyerror![]@import("community_source.zig").VersionTag {
    _ = io;
    const Sources = @import("community_source.zig");
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    for (planner_fixtures) |fixture| {
        if (!std.mem.eql(u8, fixture.repository, repository)) continue;
        try buf.appendSlice(allocator, fixture.commit);
        try buf.appendSlice(allocator, "\trefs/tags/");
        try buf.appendSlice(allocator, fixture.reference);
        try buf.append(allocator, '\n');
    }
    return Sources.stableVersionTagsDescending(allocator, buf.items);
}

fn plannerFakeHash(allocator: std.mem.Allocator, io: std.Io, url: []const u8) anyerror![]u8 {
    _ = io;
    _ = url;
    return allocator.dupe(u8, "gameplay_tags-0.1.0-cWqrsu_mAACms3bq0mvyb0HXHocfQAkPNtCJdxr0fque");
}

fn plannerFakeManifest(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo) anyerror![]const u8 {
    _ = io;
    for (planner_fixtures) |fixture| {
        if (std.mem.eql(u8, fixture.commit, pkg.commit)) return allocator.dupe(u8, fixture.manifest);
    }
    return error.MissingIntegrationMetadata;
}

fn plannerForTest(a: std.mem.Allocator, lock: @import("catalog.zig").Lock) ManagedPlanner {
    return .{ .a = a, .io = std.testing.io, .lock = lock, .fetch = .{
        .commit = plannerFakeCommit,
        .version_tags = plannerFakeVersionTags,
        .archive_hash = plannerFakeHash,
        .manifest = plannerFakeManifest,
    } };
}

test "planner orders dependencies before dependents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var planner = plannerForTest(arena.allocator(), .{});
    _ = try planner.visitOfficial("app@1.0.0", 0, null);
    try std.testing.expectEqual(@as(usize, 2), planner.selected.items.len);
    try std.testing.expectEqualStrings("base", planner.selected.items[0].name);
    try std.testing.expectEqualStrings("app", planner.selected.items[1].name);
}

test "planner rejects a dependency cycle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var planner = plannerForTest(arena.allocator(), .{});
    try std.testing.expectError(error.PackageDependencyCycle, planner.visitOfficial("cyc-a@1.0.0", 0, null));
}

test "planner rejects two versions of one package in one plan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var planner = plannerForTest(arena.allocator(), .{});
    try std.testing.expectError(error.PackageVersionConflict, planner.visitOfficial("conflict-root@1.0.0", 0, null));
}

test "planner refuses a locked package whose commit changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lock: @import("catalog.zig").Lock = .{ .packages = &.{.{
        .name = "base",
        .version = "1.0.0",
        .module = "base_mod",
        .kind = .zig_module,
        .commit = planner_commit_a,
        .zig_hash = "gameplay_tags-0.1.0-cWqrsu_mAACms3bq0mvyb0HXHocfQAkPNtCJdxr0fque",
    }} };
    var planner = plannerForTest(arena.allocator(), lock);
    try std.testing.expectError(error.PackageLockConflict, planner.visitOfficial("base", 0, null));
}

test "ZG-009 bare official resolution selects the newest SDK-compatible tag and skips incompatible newer tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var planner = plannerForTest(arena.allocator(), .{ .sdk_version = "0.4.0" });
    const selected = try planner.visitOfficial("compat", 0, null);
    try std.testing.expectEqualStrings("compat", selected.name);
    try std.testing.expectEqualStrings("0.2.0", selected.version);
    try std.testing.expectEqualStrings(planner_commit_compat_02, selected.commit);
}

test "ZG-009 bare official resolution fails with IncompatibleCommunitySdk when no tag supports the current SDK" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var planner = plannerForTest(arena.allocator(), .{ .sdk_version = "0.4.0" });
    try std.testing.expectError(error.IncompatibleCommunitySdk, planner.visitOfficial("future-only", 0, null));
}

test "ZG-009 explicit incompatible version request still fails with IncompatibleCommunitySdk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var planner = plannerForTest(arena.allocator(), .{ .sdk_version = "0.4.0" });
    try std.testing.expectError(error.IncompatibleCommunitySdk, planner.visitOfficial("compat@0.3.0", 0, null));
}

test "ZG-009 locked package retains its pinned version even when a newer compatible tag exists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lock: @import("catalog.zig").Lock = .{
        .sdk_version = "0.4.0",
        .packages = &.{.{
            .name = "compat",
            .version = "0.1.0",
            .module = "compat_mod",
            .kind = .zig_module,
            .commit = planner_commit_compat_01,
            .zig_hash = "gameplay_tags-0.1.0-cWqrsu_mAACms3bq0mvyb0HXHocfQAkPNtCJdxr0fque",
        }},
    };
    var planner = plannerForTest(arena.allocator(), lock);
    const selected = try planner.visitOfficial("compat", 0, null);
    try std.testing.expectEqualStrings("0.1.0", selected.version);
    try std.testing.expectEqualStrings(planner_commit_compat_01, selected.commit);
}
