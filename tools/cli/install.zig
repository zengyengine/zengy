//! Package installation: official packages, plugin specs, `game.toml` installs and manifest provisioning.

const std = @import("std");
const builtin = @import("builtin");
const toml_format = @import("toml_format");
const pkg_manifest = @import("pkg_manifest.zig");
const OfficialPackageInfo = @import("catalog.zig").OfficialPackageInfo;
const runShell = @import("process.zig").runShell;
const hasCommand = @import("process.zig").hasCommand;
const fileExists = @import("process.zig").fileExists;
const runArgv = @import("process.zig").runArgv;
const cwdFileExists = @import("process.zig").cwdFileExists;
const runArgvIn = @import("process.zig").runArgvIn;
const writeFileRelative = @import("project.zig").writeFileRelative;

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
    const destination = try std.fmt.allocPrint(allocator, ".zengy/plugins/{s}/{s}", .{ pkg.name, pkg.commit });
    defer allocator.free(destination);
    try compileAndInstallPluginDirTo(allocator, io, cache_dir, pkg.name, destination);
    var installed = try std.Io.Dir.cwd().openDir(io, destination, .{ .iterate = true });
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
    const name = library orelse return error.PluginBuildOutputMissing;
    try provisionPackageDir(allocator, io, cache_dir);
    const receipt = try std.fmt.allocPrint(allocator, ".zengy/plugins/{s}/entry.txt", .{pkg.name});
    defer allocator.free(receipt);
    const value = try std.fmt.allocPrint(allocator, "{s}/{s}\n", .{ pkg.commit, name });
    defer allocator.free(value);
    const revision_receipt = try std.fmt.allocPrint(allocator, "{s}/entry.txt", .{destination});
    defer allocator.free(revision_receipt);
    try writeFileRelative(io, revision_receipt, value);
    try writeFileRelative(io, receipt, value);
    if ((try @import("project.zig").managedProfile(allocator, io)) != null) {
        std.debug.print("[zengy] Installed '{s}'. Managed composition selects this provider automatically.\n", .{pkg.name});
    } else {
        std.debug.print("[zengy] Installed '{s}'. Select it explicitly in game.toml plugins to activate it.\n", .{pkg.name});
    }
}

/// Build editable native sources into an isolated local cache. No Git pin or
/// immutable receipt is fabricated for a local directory.
fn installNativeLocal(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = pkg.local_path orelse return error.InvalidLocalPackagePath;
    const staging = try std.fmt.allocPrint(a, ".zengy/plugins/{s}/local-stage", .{pkg.name});
    const destination = try std.fmt.allocPrint(a, ".zengy/plugins/{s}/local", .{pkg.name});
    const cwd = std.Io.Dir.cwd();
    // The staging directory is owned by this package installer, never the source checkout.
    try cwd.deleteTree(io, staging);
    defer cwd.deleteTree(io, staging) catch {};
    try compileAndInstallPluginDirTo(a, io, source, pkg.name, staging);
    var staged = try cwd.openDir(io, staging, .{ .iterate = true });
    defer staged.close(io);
    var iter = staged.iterate();
    var library: ?[]const u8 = null;
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file or !isPluginLib(entry.name)) continue;
        if (library != null) return error.AmbiguousNativePluginEntry;
        for (entry.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidPluginEntry;
        library = try a.dupe(u8, entry.name);
    }
    const name = library orelse return error.PluginBuildOutputMissing;
    try cwd.createDirPath(io, destination);
    var installed = try cwd.openDir(io, destination, .{});
    defer installed.close(io);
    try staged.copyFile(name, installed, name, io, .{});
    const receipt = try std.fmt.allocPrint(a, "{s}/entry.txt", .{destination});
    const value = try std.fmt.allocPrint(a, "local/{s}\n", .{name});
    var file = try cwd.createFileAtomic(io, receipt, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, value);
    try file.replace(io);
}

/// Rebuild local native packages before each managed run, after the composer
/// has checked that the editable integration manifests still match the lock.
pub fn refreshLocalNative(allocator: std.mem.Allocator, io: std.Io) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = @import("catalog.zig");
    const lock = try catalog.readLock(a, io);
    for (lock.packages) |entry| {
        if (entry.local_path != null and entry.kind == .native_plugin) {
            try installNativeLocal(a, io, try catalog.packageFromLock(a, entry));
        }
    }
}

/// Read metadata from the exact verified source commit, not a mutable branch.
fn integrationManifest(allocator: std.mem.Allocator, io: std.Io, pkg: OfficialPackageInfo) ![]const u8 {
    const dir = try std.fmt.allocPrint(allocator, ".zengy/cache/metadata/{s}/{s}", .{ pkg.name, pkg.commit });
    try std.Io.Dir.cwd().createDirPath(io, dir);
    if (!fileExists(allocator, io, dir, "HEAD")) try runArgvIn(allocator, io, &.{ "git", "init", "--bare", "." }, dir);
    try runArgvIn(allocator, io, &.{ "git", "fetch", "--depth=1", pkg.repository, pkg.commit }, dir);
    const object = try std.fmt.allocPrint(allocator, "{s}:zengy.toml", .{pkg.commit});
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "git", "show", object }, .cwd = .{ .path = dir } });
    switch (result.term) {
        .exited => |code| if (code != 0) return error.MissingIntegrationMetadata,
        else => return error.MissingIntegrationMetadata,
    }
    if (result.stdout.len > 1024 * 1024) return error.PackageManifestTooLarge;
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

    fn record(self: *ManagedPlanner, package: OfficialPackageInfo, bytes: []const u8) !void {
        self.lock = try Catalog.mergeLock(self.a, self.lock, &.{package});
        const entries = try self.a.dupe(Catalog.LockEntry, self.lock.packages);
        for (entries) |*entry| {
            if (!std.mem.eql(u8, entry.name, package.name)) continue;
            if (entry.integration_manifest.len != 0 and !std.mem.eql(u8, entry.integration_manifest, bytes)) return error.PackageIntegrationChanged;
            entry.integration_manifest = bytes;
        }
        self.lock.packages = entries;
        for (self.selected.items) |existing| {
            if (std.mem.eql(u8, existing.name, package.name)) return;
        }
        try self.selected.append(self.a, package);
    }

    fn visitRegistry(self: *ManagedPlanner, requirement: pkg_manifest.PackageRequirement) !void {
        const spec = try std.fmt.allocPrint(self.a, "{s}@{s}", .{ requirement.name, requirement.version });
        const plan = try Catalog.fetchPlan(self.a, self.io, spec, self.lock);
        for (plan) |package| {
            if (self.visiting.contains(package.name)) return error.PackageDependencyCycle;
            try verifyPackageArchive(self.a, self.io, package);
            try self.record(package, try integrationManifest(self.a, self.io, package));
        }
    }

    fn visit(self: *ManagedPlanner, spec: []const u8, local: bool, depth: usize, expected: ?pkg_manifest.PackageRequirement) anyerror!OfficialPackageInfo {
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
            for (relative) |*c| if (c.* == '\\') { c.* = '/'; };
            if (!Catalog.validLocalPath(relative)) return error.InvalidLocalPackagePath;
            package.local_path = relative;
            const metadata_path = try std.fs.path.join(a, &.{ relative, "zengy.toml" });
            break :blk try std.Io.Dir.cwd().readFileAlloc(io, metadata_path, a, .limited(1024 * 1024));
        } else blk: {
            const source = try Sources.parse(a, spec);
            package.repository = source.repository;
            package.commit = try Sources.resolveCommit(a, io, source);
            package.url = try std.fmt.allocPrint(a, "{s}/archive/{s}.tar.gz", .{ source.repository, package.commit });
            package.community = true;
            package.zig_hash = try fetchArchiveHash(a, io, package.url);
            break :blk try integrationManifest(a, io, package);
        };
        const metadata = try pkg_manifest.parse(a, bytes);
        const integration = metadata.integration orelse return error.MissingIntegrationMetadata;
        if (!std.mem.eql(u8, metadata.engine, Catalog.engine_version)) return error.IncompatibleCommunitySdk;
        _ = std.SemanticVersion.parse(metadata.version) catch return error.InvalidPackageVersion;
        if (metadata.dependencies.len != 0 or metadata.installs.len != 0) return error.CommunityProvisioningUnsupported;
        package.name = metadata.name;
        package.version = metadata.version;
        if (expected) |requirement| {
            if (!std.mem.eql(u8, requirement.name, package.name) or !std.mem.eql(u8, requirement.version, package.version)) return error.PackageRequirementMismatch;
        }
        if (integration.registration == .native_plugin) {
            package.kind = .native_plugin;
            const alias = try a.dupe(u8, metadata.name);
            for (alias) |*c| if (c.* == '-') { c.* = '_'; };
            package.module = alias;
        } else package.module = integration.module;
        if (self.visiting.contains(package.name)) return error.PackageDependencyCycle;
        try self.visiting.put(a, package.name, {});
        defer _ = self.visiting.remove(package.name);

        const edges = try a.alloc(Catalog.Requirement, metadata.requires.len);
        for (metadata.requires, 0..) |requirement, i| {
            if (requirement.source.len == 0) {
                try self.visitRegistry(requirement);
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
    else blk: {
        const name = if (std.mem.indexOfScalar(u8, spec, '@')) |at| spec[0..at] else spec;
        const plan = try catalog.fetchPlan(a, io, spec, before);
        var selected: ?OfficialPackageInfo = null;
        for (plan) |package| {
            try verifyPackageArchive(a, io, package);
            try planner.record(package, try integrationManifest(a, io, package));
            if (std.mem.eql(u8, package.name, name)) selected = package;
        }
        break :blk selected orelse return error.PackageNotPublished;
    };
    return .{ .lock = try catalog.markDirect(a, planner.lock, root.name), .root = root, .selected = planner.selected.items };
}

pub fn installAuthorAliases(a: std.mem.Allocator, io: std.Io, before: @import("catalog.zig").Lock, plan: []const OfficialPackageInfo) !void {
    for (plan) |package| if (package.kind == .native_plugin) return error.AuthorNativeDependencyUnsupported;
    const zon = try snapshotZon(a, io) orelse return error.ZigProjectRequired;
    try checkManagedAliases(a, zon, before, plan);
    try installPlan(a, io, plan);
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
    try installPlan(a, io, planner.selected.items);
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
    }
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
    const plan = try catalog.fetchPlan(arena.allocator(), io, name, locked);
    var updated_lock = try catalog.markDirect(arena.allocator(), try catalog.mergeLock(arena.allocator(), locked, plan), plan[plan.len - 1].name);
    const managed = (try @import("project.zig").managedProfile(allocator, io)) != null;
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
    try installPlan(allocator, io, plan);
    // Persist source pins only after every package in this request installed successfully.
    try catalog.writeLock(arena.allocator(), io, updated_lock);
    if (generated) |files| @import("composer.zig").writeGenerated(io, files) catch |err| {
        std.debug.print("Package installed; composition will regenerate on next run ({s}).\n", .{@errorName(err)});
    };
}

fn installPlan(allocator: std.mem.Allocator, io: std.Io, plan: []const OfficialPackageInfo) !void {
    for (plan) |pkg| {
        if (pkg.local_path != null) {
            if (pkg.kind == .native_plugin) try installNativeLocal(allocator, io, pkg) else try installLocalAlias(allocator, io, pkg);
            continue;
        }
        switch (pkg.kind) {
            .native_plugin => try installNativeOfficial(allocator, io, pkg),
            .zig_module, .runtime_provider => {
                const save_flag = try std.fmt.allocPrint(allocator, "--save-exact={s}", .{pkg.module});
                defer allocator.free(save_flag);
                try runArgv(allocator, io, &.{ "zig", "fetch", save_flag, pkg.url });
                if ((try @import("project.zig").managedProfile(allocator, io)) != null) {
                    std.debug.print("Added pinned dependency '{s}' ({s}). Managed composition registers it automatically.\n", .{ pkg.name, pkg.version });
                } else {
                    std.debug.print("Added pinned dependency '{s}' ({s}). Import and register it in your project composition.\n", .{ pkg.name, pkg.version });
                }
            },
        }
    }
}

pub fn restoreLocked(allocator: std.mem.Allocator, io: std.Io) !void {
    const catalog = @import("catalog.zig");
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lock = try catalog.readLock(a, io);
    const managed = (try @import("project.zig").managedProfile(allocator, io)) != null;
    const entries = try a.dupe(catalog.LockEntry, lock.packages);
    var plan: std.ArrayList(OfficialPackageInfo) = .empty;
    for (entries) |*entry| {
        const package = try catalog.packageFromLock(a, entry.*);
        if (package.local_path == null) try verifyPackageArchive(allocator, io, package);
        if (managed) {
            const source = if (package.local_path) |path|
                try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ path, "zengy.toml" }), a, .limited(1024 * 1024))
            else try integrationManifest(a, io, package);
            if (entry.integration_manifest.len != 0 and !std.mem.eql(u8, source, entry.integration_manifest)) return error.PackageIntegrationChanged;
            entry.integration_manifest = source;
        }
        try plan.append(a, package);
    }
    lock.packages = entries;
    const generated = if (managed) try @import("composer.zig").renderLockForProject(a, io, lock) else null;
    const original_zon = try snapshotZon(a, io);
    errdefer restoreZonOnFailure(io, original_zon);
    try installPlan(allocator, io, plan.items);
    if (entries.len != 0) try catalog.writeLock(a, io, lock);
    if (generated) |files| @import("composer.zig").writeGenerated(io, files) catch |err| {
        std.debug.print("Packages restored; composition will regenerate on next run ({s}).\n", .{@errorName(err)});
    };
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
    // Publish the updated manifest once. Restore it if committing the lock fails.
    try commands.validateZon(a, updated_zon);
    try commands.writeZonAtomically(io, "build.zig.zon", updated_zon);
    errdefer commands.writeZonAtomically(io, "build.zig.zon", original_zon) catch {};
    try catalog.writeLock(a, io, after);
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
    const repository = previous.repository orelse return error.CommunityUpdateRequiresGitPackage;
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
    if (std.mem.eql(u8, root.version, previous.version) and !std.mem.eql(u8, root.commit, previous.commit)) return error.CommunityVersionReused;
    const after = try catalog.markDirect(a, planner.lock, root.name);
    const generated = try composer.renderLockForProject(a, io, after);
    // Preflight completed without changing managed metadata. Remove the old root
    // using the existing shared-dependency logic. The outer journal restores
    // the old lock and aliases if any following installation fails.
    try removeOfficial(a, io, name);
    const zon = try snapshotZon(a, io) orelse return error.ZigProjectRequired;
    try checkManagedAliases(a, zon, retained, planner.selected.items);
    try installPlan(a, io, planner.selected.items);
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
    const plan = try catalog.fetchPlan(a, io, spec, retained);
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
    try commands.validateZon(a, updated_zon);
    try commands.writeZonAtomically(io, "build.zig.zon", updated_zon);
    errdefer commands.writeZonAtomically(io, "build.zig.zon", original_zon) catch {};
    try installPlan(allocator, io, plan);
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
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const manifest_path = try std.fmt.allocPrint(arena, "{s}/zengy.toml", .{dir});
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, arena, .limited(256 * 1024)) catch return;

    const manifest = pkg_manifest.parse(arena, bytes) catch |err| {
        std.debug.print("[zengy] Invalid {s}: {s}. Skipping package provisioning.\n", .{ manifest_path, @errorName(err) });
        return error.InvalidPackageManifest;
    };
    if (manifest.dependencies.len == 0 and manifest.installs.len == 0) return;
    const pkg_name = if (manifest.name.len != 0) manifest.name else std.fs.path.basename(dir);

    if (!cwdFileExists(io, "build.zig.zon")) {
        std.debug.print("[zengy] '{s}': no build.zig.zon here (game.toml project); runtime libraries come with zengy-runtime.\n", .{pkg_name});
        return;
    }

    for (manifest.dependencies) |d| {
        if (!pkg_manifest.platformMatches(d.platforms, pkg_manifest.host_platform)) continue;
        std.debug.print("[zengy] Fetching '{s}' for '{s}' (hash verified by zig)...\n", .{ d.name, pkg_name });
        const save_flag = try std.fmt.allocPrint(arena, "--save={s}", .{d.name});
        try runArgv(allocator, io, &.{ "zig", "fetch", save_flag, d.url });
    }

    if (manifest.installs.len == 0) return;
    if (!cwdFileExists(io, "build.zig")) {
        std.debug.print("[zengy] '{s}': no build.zig found; cannot install runtime files.\n", .{pkg_name});
        return;
    }
    const block = try pkg_manifest.renderBlock(arena, pkg_name, manifest);
    const build_src = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig", arena, .limited(4 * 1024 * 1024));
    const updated = pkg_manifest.applyBlock(arena, build_src, pkg_name, block) catch |err| switch (err) {
        error.NoAnchor => {
            std.debug.print(
                "[zengy] build.zig has no '{s}' anchor. Add that line inside build() after `const target = ...`, then re-run, or paste this block manually:\n\n{s}\n",
                .{ pkg_manifest.ANCHOR, block },
            );
            return;
        },
        else => return err,
    };
    if (!std.mem.eql(u8, build_src, updated)) {
        try writeFileRelative(io, "build.zig", updated);
        std.debug.print("[zengy] Updated build.zig hooks for '{s}' (zig-out/bin install of runtime files).\n", .{pkg_name});
    }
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
    try provisionPackageDir(allocator, io, dir_path);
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

    // 3. Official optional package catalog fallback
    try installOfficialPackage(allocator, io, spec);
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
