//! Package identities and lock state. Package sources are resolved by the caller, not a central registry.
const std = @import("std");

pub const PackageKind = enum { native_plugin, zig_module, runtime_provider };
pub const engine_version = "0.3.0";
pub const OfficialPackageInfo = struct {
    name: []const u8,
    module: []const u8,
    summary: []const u8,
    repository: []const u8,
    kind: PackageKind,
    version: []const u8 = "",
    dependencies: []const Requirement = &.{},
    commit: []const u8 = "",
    zig_hash: []const u8 = "",
    url: []const u8 = "",
    community: bool = false,
    local_path: ?[]const u8 = null,
    external_dependencies: []const ExternalDependency = &.{},
    artifact_revision: []const u8 = "",
};

/// Immutable pins for artifacts declared by a package's zengy.toml.
pub const ExternalDependency = struct {
    name: []const u8,
    url: []const u8,
    zig_hash: []const u8,
    platforms: []const []const u8 = &.{},
};

pub const Requirement = struct {
    name: []const u8,
    version: []const u8,
};

fn validCommit(commit: []const u8) bool {
    if (commit.len != 40) return false;
    for (commit) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

fn validHash(hash: []const u8) bool {
    if (hash.len < 32 or hash.len > 160) return false;
    for (hash) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

fn validIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

fn validName(name: []const u8, comptime separator: u8) bool {
    if (name.len == 0 or name.len > 80 or name[0] < 'a' or name[0] > 'z') return false;
    for (name) |c| if (!(c >= 'a' and c <= 'z') and !std.ascii.isDigit(c) and c != separator) return false;
    return true;
}

pub const LockEntry = struct {
    name: []const u8,
    version: []const u8,
    module: []const u8,
    kind: PackageKind,
    commit: []const u8,
    zig_hash: []const u8,
    integration_manifest: []const u8 = "",
    repository: ?[]const u8 = null,
    local_path: ?[]const u8 = null,
    direct: bool = true,
    dependencies: ?[]const Requirement = null,
    external_dependencies: []const ExternalDependency = &.{},
    artifact_revision: []const u8 = "",
};

pub const Lock = struct {
    schema_version: u32 = 1,
    sdk_version: []const u8 = engine_version,
    sdk_revision: []const u8 = "",
    sdk_source_path: []const u8 = "",
    packages: []const LockEntry = &.{},
};

pub const lock_path = "zengy.lock.json";

/// Select a platform-specific artifact slot while keeping the package lock portable.
pub fn hostArtifactRevision(allocator: std.mem.Allocator, source_revision: []const u8, os: []const u8, arch: []const u8) ![]const u8 {
    if (!validCommit(source_revision) or os.len == 0 or arch.len == 0) return error.InvalidArtifactRevision;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(source_revision);
    hasher.update("\x00");
    hasher.update(os);
    hasher.update("\x00");
    hasher.update(arch);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, hex[0..40]);
}

/// Official packages resolve from `zengyengine/<name>`, so the lock stores no repository for them.
/// Only a non-official Git source is recorded, which keeps `update` and `requires` identity checks consistent.
fn isOfficialRepository(package: OfficialPackageInfo) bool {
    var buffer: [256]u8 = undefined;
    const expected = std.fmt.bufPrint(&buffer, "https://github.com/zengyengine/{s}", .{package.name}) catch return false;
    return std.mem.eql(u8, package.repository, expected);
}

fn lockEntry(package: OfficialPackageInfo) LockEntry {
    return .{ .name = package.name, .version = package.version, .module = package.module, .kind = package.kind, .commit = package.commit, .zig_hash = package.zig_hash, .direct = false, .dependencies = package.dependencies, .repository = if (package.community and !isOfficialRepository(package)) package.repository else null, .local_path = package.local_path, .external_dependencies = package.external_dependencies, .artifact_revision = package.artifact_revision };
}

pub fn sameExternalDependencyPins(a: []const ExternalDependency, b: []const ExternalDependency) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left.name, right.name) or !std.mem.eql(u8, left.url, right.url) or !std.mem.eql(u8, left.zig_hash, right.zig_hash) or left.platforms.len != right.platforms.len) return false;
        for (left.platforms, right.platforms) |left_platform, right_platform| if (!std.mem.eql(u8, left_platform, right_platform)) return false;
    }
    return true;
}

fn sameRequirements(a: []const Requirement, b: []const Requirement) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left.name, right.name) or !std.mem.eql(u8, left.version, right.version)) return false;
    }
    return true;
}

fn sameEntry(a: LockEntry, b: LockEntry) bool {
    if ((a.local_path == null) != (b.local_path == null)) return false;
    if (a.local_path) |path| if (!std.mem.eql(u8, path, b.local_path.?)) return false;
    if ((a.repository == null) != (b.repository == null)) return false;
    if (a.repository) |repository| {
        if (!std.mem.eql(u8, repository, b.repository.?)) return false;
    }
    return std.mem.eql(u8, a.name, b.name) and
        std.mem.eql(u8, a.version, b.version) and
        std.mem.eql(u8, a.module, b.module) and
        a.kind == b.kind and
        std.mem.eql(u8, a.commit, b.commit) and
        std.mem.eql(u8, a.zig_hash, b.zig_hash);
}

pub fn validLocalPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or std.fs.path.isAbsolute(path) or path[0] == '/' or path[0] == '\\') return false;
    for (path) |c| if (c < 32 or c == 127 or c == ':' or c == '\\') return false;
    return !std.mem.eql(u8, path, ".");
}

fn validateLock(lock: Lock) !void {
    if (lock.schema_version != 1) return error.IncompatiblePackageLock;
    _ = std.SemanticVersion.parse(lock.sdk_version) catch return error.IncompatiblePackageLock;
    if (lock.sdk_revision.len != 0 and !validCommit(lock.sdk_revision)) return error.InvalidPackageLock;
    if (lock.sdk_source_path.len != 0 and !validLocalPath(lock.sdk_source_path)) return error.InvalidPackageLock;
    if (lock.packages.len > 512) return error.PackageGraphTooLarge;
    for (lock.packages, 0..) |entry, index| {
        if (!validName(entry.name, '-') or !validName(entry.module, '_')) return error.InvalidPackageLock;
        if (entry.local_path) |path| {
            if (!validLocalPath(path) or entry.repository != null or entry.commit.len != 0 or entry.zig_hash.len != 0) return error.InvalidPackageLock;
        } else if (!validCommit(entry.commit) or !validHash(entry.zig_hash)) return error.InvalidPackageLock;
        if (entry.artifact_revision.len != 0 and (entry.kind != .native_plugin or !validCommit(entry.artifact_revision))) return error.InvalidPackageLock;
        _ = std.SemanticVersion.parse(entry.version) catch return error.InvalidPackageLock;
        if (std.mem.eql(u8, entry.module, "zengy")) return error.InvalidPackageLock;
        if (entry.repository) |repository| {
            if (!@import("community_source.zig").isRepository(repository)) return error.InvalidPackageLock;
        }
        for (lock.packages[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, entry.name) or std.mem.eql(u8, previous.module, entry.module)) return error.InvalidPackageLock;
        }
        if (entry.dependencies) |dependencies| {
            for (dependencies, 0..) |dep, dep_index| {
                for (dependencies[0..dep_index]) |previous_dep| {
                    if (std.mem.eql(u8, previous_dep.name, dep.name)) return error.InvalidPackageLock;
                }
                var found = false;
                for (lock.packages[0..index]) |previous| {
                    if (std.mem.eql(u8, previous.name, dep.name) and std.mem.eql(u8, previous.version, dep.version)) found = true;
                }
                if (!found) return error.InvalidPackageLock;
            }
        }
        for (entry.external_dependencies, 0..) |dependency, dep_index| {
            if (!validIdentifier(dependency.name) or !std.mem.startsWith(u8, dependency.url, "https://") or !validHash(dependency.zig_hash)) return error.InvalidPackageLock;
            for (dependency.url) |c| if (c <= 0x20 or c == 0x7f or c == '"' or c == '\\' or c == '\'') return error.InvalidPackageLock;
            for (dependency.platforms, 0..) |platform, platform_index| {
                const dash = std.mem.indexOfScalar(u8, platform, '-') orelse return error.InvalidPackageLock;
                if (!validName(platform[0..dash], '_') or !validName(platform[dash + 1 ..], '_')) return error.InvalidPackageLock;
                for (dependency.platforms[0..platform_index]) |previous| if (std.mem.eql(u8, previous, platform)) return error.InvalidPackageLock;
            }
            for (entry.external_dependencies[0..dep_index]) |previous| if (std.mem.eql(u8, previous.name, dependency.name)) return error.InvalidPackageLock;
            for (lock.packages) |previous_package| {
                if (std.mem.eql(u8, previous_package.module, dependency.name)) return error.PackageAliasConflict;
            }
            for (lock.packages[0..index]) |previous_package| {
                for (previous_package.external_dependencies) |previous| {
                    if (!std.mem.eql(u8, previous.name, dependency.name)) continue;
                    if (!std.mem.eql(u8, previous.url, dependency.url) or !std.mem.eql(u8, previous.zig_hash, dependency.zig_hash) or previous.platforms.len != dependency.platforms.len) return error.ExternalDependencyAliasConflict;
                    for (previous.platforms, dependency.platforms) |left, right| if (!std.mem.eql(u8, left, right)) return error.ExternalDependencyAliasConflict;
                }
            }
        }
    }
}

pub fn readLock(allocator: std.mem.Allocator, io: std.Io) !Lock {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, lock_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer allocator.free(bytes);
    const lock = try std.json.parseFromSliceLeaky(Lock, allocator, bytes, .{ .allocate = .alloc_always });
    try validateLock(lock);
    return lock;
}

/// Preserve the pins of all previously installed official packages.
pub fn mergeLock(allocator: std.mem.Allocator, old: Lock, plan: []const OfficialPackageInfo) !Lock {
    try validateLock(old);
    var entries: std.ArrayList(LockEntry) = .empty;
    try entries.appendSlice(allocator, old.packages);
    for (plan) |package| {
        const candidate = lockEntry(package);
        var found = false;
        for (entries.items) |*entry| {
            if (std.mem.eql(u8, entry.name, candidate.name)) {
                if (!sameEntry(entry.*, candidate)) return error.PackageLockConflict;
                if (entry.dependencies) |previous| {
                    if (!sameRequirements(previous, package.dependencies)) return error.PackageDependencyGraphChanged;
                } else entry.dependencies = candidate.dependencies;
                if (candidate.external_dependencies.len != 0 and entry.external_dependencies.len != 0 and !sameExternalDependencyPins(entry.external_dependencies, candidate.external_dependencies)) return error.PackageExternalDependencyChanged;
                if (candidate.external_dependencies.len != 0 and entry.external_dependencies.len == 0) {
                    entry.external_dependencies = candidate.external_dependencies;
                } else if (candidate.local_path != null and candidate.external_dependencies.len == 0) {
                    entry.external_dependencies = &.{};
                }
                found = true;
                break;
            }
            if (std.mem.eql(u8, entry.module, candidate.module)) return error.PackageModuleConflict;
        }
        if (!found) try entries.append(allocator, candidate);
    }
    const result: Lock = .{ .sdk_version = old.sdk_version, .sdk_revision = old.sdk_revision, .sdk_source_path = old.sdk_source_path, .packages = entries.items };
    try validateLock(result);
    return result;
}

/// Explicitly requested roots are distinct from packages selected only as dependencies.
pub fn markDirect(allocator: std.mem.Allocator, lock: Lock, name: []const u8) !Lock {
    const entries = try allocator.dupe(LockEntry, lock.packages);
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            entry.direct = true;
            return .{ .sdk_version = lock.sdk_version, .sdk_revision = lock.sdk_revision, .sdk_source_path = lock.sdk_source_path, .packages = entries };
        }
    }
    return error.PackageNotInstalled;
}

/// Preserve every other explicit root and its transitive closure. Refuse legacy locks without graph metadata.
pub fn removeRoot(allocator: std.mem.Allocator, lock: Lock, name: []const u8) !Lock {
    try validateLock(lock);
    var target: ?usize = null;
    const keep = try allocator.alloc(bool, lock.packages.len);
    defer allocator.free(keep);
    for (lock.packages, 0..) |entry, i| {
        if (entry.dependencies == null) return error.PackageDependencyGraphUnknown;
        const is_target = std.mem.eql(u8, entry.name, name);
        if (is_target) target = i;
        keep[i] = entry.direct and !is_target;
    }
    const index = target orelse return error.PackageNotInstalled;
    if (!lock.packages[index].direct) return error.PackageStillRequired;
    var i = lock.packages.len;
    while (i > 0) {
        i -= 1;
        if (!keep[i]) continue;
        for (lock.packages[i].dependencies.?) |dep| {
            for (lock.packages[0..i], 0..) |previous, j| {
                if (std.mem.eql(u8, previous.name, dep.name)) keep[j] = true;
            }
        }
    }
    if (keep[index]) return error.PackageStillRequired;
    var entries: std.ArrayList(LockEntry) = .empty;
    for (lock.packages, keep) |entry, retained| {
        if (retained) try entries.append(allocator, entry);
    }
    const result: Lock = .{ .sdk_version = lock.sdk_version, .sdk_revision = lock.sdk_revision, .sdk_source_path = lock.sdk_source_path, .packages = entries.items };
    try validateLock(result);
    return result;
}

/// Replace one direct source root with a pre-resolved immutable graph while retaining other roots.
/// The candidate must preserve the package name and must not reuse its prior version at a new commit.
pub fn replaceDirectRoot(allocator: std.mem.Allocator, before: Lock, name: []const u8, plan: []const OfficialPackageInfo) !Lock {
    for (plan) |candidate| {
        if (candidate.commit.len == 0) continue;
        for (before.packages) |previous| {
            if (!std.mem.eql(u8, candidate.name, previous.name) or !std.mem.eql(u8, candidate.version, previous.version)) continue;
            if (previous.commit.len != 0 and !std.mem.eql(u8, candidate.commit, previous.commit)) return error.PackageVersionReused;
        }
    }
    var previous: ?LockEntry = null;
    for (before.packages) |entry| if (std.mem.eql(u8, entry.name, name)) {
        previous = entry;
    };
    const old = previous orelse return error.PackageNotInstalled;
    if (!old.direct) return error.PackageStillRequired;

    var candidate: ?OfficialPackageInfo = null;
    for (plan) |package| if (std.mem.eql(u8, package.name, name)) {
        if (candidate != null) return error.DuplicatePackage;
        candidate = package;
    };
    const root = candidate orelse return error.PackageNotInstalled;
    const expected_repo = old.repository orelse if (old.local_path == null)
        try std.fmt.allocPrint(allocator, "https://github.com/zengyengine/{s}", .{old.name})
    else
        return error.PackageSourceMismatch;
    if (!root.community or !std.mem.eql(u8, expected_repo, root.repository)) return error.PackageSourceMismatch;
    if (std.mem.eql(u8, root.version, old.version) and !std.mem.eql(u8, root.commit, old.commit)) return error.PackageVersionReused;

    const retained = try removeRoot(allocator, before, name);
    const merged = try mergeLock(allocator, retained, plan);
    return markDirect(allocator, merged, name);
}

/// Reconstruct an official source identity from the lock without consulting the registry.
pub fn packageFromLock(allocator: std.mem.Allocator, entry: LockEntry) !OfficialPackageInfo {
    if (!validName(entry.name, '-') or !validName(entry.module, '_')) return error.InvalidPackageLock;
    if (entry.local_path) |path| {
        if (!validLocalPath(path) or entry.repository != null or entry.commit.len != 0 or entry.zig_hash.len != 0) return error.InvalidPackageLock;
        return .{ .name = entry.name, .module = entry.module, .summary = "", .repository = "", .kind = entry.kind, .version = entry.version, .dependencies = entry.dependencies orelse &.{}, .local_path = path, .artifact_revision = entry.artifact_revision };
    }
    if (!validCommit(entry.commit) or !validHash(entry.zig_hash)) return error.InvalidPackageLock;
    const repo = entry.repository orelse try std.fmt.allocPrint(allocator, "https://github.com/zengyengine/{s}", .{entry.name});
    if (!@import("community_source.zig").isRepository(repo)) return error.InvalidPackageLock;
    return .{
        .name = entry.name,
        .module = entry.module,
        .summary = "",
        .repository = repo,
        .kind = entry.kind,
        .version = entry.version,
        .commit = entry.commit,
        .zig_hash = entry.zig_hash,
        .dependencies = entry.dependencies orelse &.{},
        .community = entry.repository != null,
        .url = try std.fmt.allocPrint(allocator, "{s}/archive/{s}.tar.gz", .{ repo, entry.commit }),
        .external_dependencies = entry.external_dependencies,
        .artifact_revision = entry.artifact_revision,
    };
}

pub fn writeLock(allocator: std.mem.Allocator, io: std.Io, lock: Lock) !void {
    try validateLock(lock);
    const json = try std.json.Stringify.valueAlloc(allocator, lock, .{ .whitespace = .indent_2 });
    defer allocator.free(json);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, lock_path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, json);
    try file.file.writeStreamingAll(io, "\n");
    try file.replace(io);
}

test "package lock preserves and rejects changed external artifact pins" {
    const pin_a: ExternalDependency = .{ .name = "native_sdk", .url = "https://example.test/sdk.zip", .zig_hash = "native_sdk-v1-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" };
    const pin_b: ExternalDependency = .{ .name = "native_sdk", .url = "https://example.test/sdk.zip", .zig_hash = "native_sdk-v1-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" };
    const first: OfficialPackageInfo = .{
        .name = "extension",
        .module = "extension",
        .summary = "",
        .repository = "https://github.com/zengyengine/extension",
        .kind = .zig_module,
        .version = "1.0.0",
        .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .zig_hash = "extension-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .url = "https://github.com/zengyengine/extension/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz",
        .external_dependencies = &.{pin_a},
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const locked = try mergeLock(a, .{}, &.{first});
    try std.testing.expect(sameExternalDependencyPins(locked.packages[0].external_dependencies, &.{pin_a}));
    var changed = first;
    changed.external_dependencies = &.{pin_b};
    try std.testing.expectError(error.PackageExternalDependencyChanged, mergeLock(a, locked, &.{changed}));
}

test "package lock rejects unsafe external dependency pins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const entry: LockEntry = .{
        .name = "extension",
        .module = "extension",
        .version = "1.0.0",
        .kind = .zig_module,
        .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .zig_hash = "extension-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .external_dependencies = &.{.{ .name = "native_sdk", .url = "http://example.test/sdk.zip", .zig_hash = "native_sdk-v1-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }},
    };
    try std.testing.expectError(error.InvalidPackageLock, validateLock(.{ .packages = &.{entry} }));
}

test "remove direct root retains shared and separately selected dependencies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shared: LockEntry = .{ .name = "shared", .module = "shared", .version = "1.0.0", .kind = .zig_module, .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .zig_hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .dependencies = &.{}, .direct = false };
    var left = shared;
    left.name = "left";
    left.module = "left";
    left.direct = true;
    left.dependencies = &.{.{ .name = "shared", .version = "1.0.0" }};
    var right = left;
    right.name = "right";
    right.module = "right";
    const initial: Lock = .{ .packages = &.{ shared, left, right } };
    try std.testing.expectError(error.PackageStillRequired, removeRoot(a, initial, "shared"));
    const after_left = try removeRoot(a, initial, "left");
    try std.testing.expectEqual(@as(usize, 2), after_left.packages.len);
    try std.testing.expectEqualStrings("shared", after_left.packages[0].name);
    const empty = try removeRoot(a, after_left, "right");
    try std.testing.expectEqual(@as(usize, 0), empty.packages.len);
    const direct_shared = try markDirect(a, after_left, "shared");
    const retained = try removeRoot(a, direct_shared, "right");
    try std.testing.expectEqual(@as(usize, 1), retained.packages.len);
    try std.testing.expectEqualStrings("shared", retained.packages[0].name);
}

fn communityFixturePackage(name: []const u8, version: []const u8, commit: []const u8, dependencies: []const Requirement) OfficialPackageInfo {
    return .{
        .name = name,
        .module = if (std.mem.eql(u8, name, "old-only")) "old_only" else if (std.mem.eql(u8, name, "other-root")) "other_root" else if (std.mem.eql(u8, name, "new-only")) "new_only" else name,
        .summary = "fixture",
        .repository = "https://github.com/fixture-org/packages",
        .kind = .zig_module,
        .version = version,
        .dependencies = dependencies,
        .commit = commit,
        .zig_hash = "fixture-package-content-hash-0123456789",
        .url = "https://github.com/fixture-org/packages/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz",
        .community = true,
    };
}

test "community root replacement updates graph and preserves shared unrelated roots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old_only = communityFixturePackage("old-only", "1.0.0", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", &.{});
    const shared = communityFixturePackage("shared", "1.0.0", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", &.{});
    const old_root = communityFixturePackage("root", "1.0.0", "cccccccccccccccccccccccccccccccccccccccc", &.{
        .{ .name = "old-only", .version = "1.0.0" },
        .{ .name = "shared", .version = "1.0.0" },
    });
    const other_root = communityFixturePackage("other-root", "1.0.0", "dddddddddddddddddddddddddddddddddddddddd", &.{.{ .name = "shared", .version = "1.0.0" }});
    var before = try mergeLock(a, .{}, &.{ old_only, shared, old_root, other_root });
    before = try markDirect(a, before, "root");
    before = try markDirect(a, before, "other-root");

    const new_only = communityFixturePackage("new-only", "2.0.0", "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", &.{});
    const new_root = communityFixturePackage("root", "2.0.0", "ffffffffffffffffffffffffffffffffffffffff", &.{.{ .name = "new-only", .version = "2.0.0" }});
    const after = try replaceDirectRoot(a, before, "root", &.{ new_only, new_root });
    try std.testing.expectEqual(@as(usize, 4), after.packages.len);
    try std.testing.expectEqualStrings("shared", after.packages[0].name);
    try std.testing.expectEqualStrings("other-root", after.packages[1].name);
    try std.testing.expectEqualStrings("new-only", after.packages[2].name);
    try std.testing.expectEqualStrings("root", after.packages[3].name);
    try std.testing.expect(!after.packages[0].direct);
    try std.testing.expect(after.packages[1].direct);
    try std.testing.expect(!after.packages[2].direct);
    try std.testing.expect(after.packages[3].direct);
    try std.testing.expect(findLockEntry(after, "old-only") == null);
    try std.testing.expectEqualStrings("cccccccccccccccccccccccccccccccccccccccc", findLockEntry(before, "root").?.commit);
}

test "community root replacement refuses version reuse and conflicting retained pins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shared_v1 = communityFixturePackage("shared", "1.0.0", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", &.{});
    const root_old = communityFixturePackage("root", "1.0.0", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", &.{.{ .name = "shared", .version = "1.0.0" }});
    var before = try mergeLock(a, .{}, &.{ shared_v1, root_old });
    before = try markDirect(a, before, "root");
    before = try markDirect(a, before, "shared");

    const reused = communityFixturePackage("root", "1.0.0", "cccccccccccccccccccccccccccccccccccccccc", &.{.{ .name = "shared", .version = "1.0.0" }});
    try std.testing.expectError(error.PackageVersionReused, replaceDirectRoot(a, before, "root", &.{ shared_v1, reused }));

    const reused_transitive = communityFixturePackage("shared", "1.0.0", "cccccccccccccccccccccccccccccccccccccccc", &.{});
    const root_v2 = communityFixturePackage("root", "2.0.0", "dddddddddddddddddddddddddddddddddddddddd", &.{.{ .name = "shared", .version = "1.0.0" }});
    try std.testing.expectError(error.PackageVersionReused, replaceDirectRoot(a, before, "root", &.{ reused_transitive, root_v2 }));

    const shared_v2 = communityFixturePackage("shared", "2.0.0", "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", &.{});
    const root_new = communityFixturePackage("root", "2.0.0", "ffffffffffffffffffffffffffffffffffffffff", &.{.{ .name = "shared", .version = "2.0.0" }});
    const conflicting_plan = [_]OfficialPackageInfo{ shared_v2, root_new };
    try std.testing.expectError(error.PackageLockConflict, replaceDirectRoot(a, before, "root", &conflicting_plan));
    try std.testing.expectEqualStrings("1.0.0", findLockEntry(before, "shared").?.version);
    try std.testing.expectEqualStrings("1.0.0", findLockEntry(before, "root").?.version);
}

fn findLockEntry(lock: Lock, name: []const u8) ?LockEntry {
    for (lock.packages) |entry| if (std.mem.eql(u8, entry.name, name)) return entry;
    return null;
}

test "editable native package survives managed lock validation and restoration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const package: OfficialPackageInfo = .{
        .name = "native-fixture",
        .module = "native_fixture",
        .summary = "",
        .repository = "",
        .kind = .native_plugin,
        .version = "0.1.0",
        .local_path = "../native_provider",
    };
    const lock = try markDirect(a, try mergeLock(a, .{}, &.{package}), package.name);
    try validateLock(lock);
    const restored = try packageFromLock(a, lock.packages[0]);
    try std.testing.expectEqual(PackageKind.native_plugin, restored.kind);
    try std.testing.expectEqualStrings("../native_provider", restored.local_path.?);
    try std.testing.expectEqualStrings("", restored.commit);
    var invalid = lock.packages[0];
    invalid.commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expectError(error.InvalidPackageLock, validateLock(.{ .packages = &.{invalid} }));
    const removed = try removeRoot(a, lock, package.name);
    try std.testing.expectEqual(@as(usize, 0), removed.packages.len);
}

test "SDK migration lock revisions are validated and preserved through root removal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const native: LockEntry = .{
        .name = "native-provider",
        .version = "1.0.0",
        .module = "native_provider",
        .kind = .native_plugin,
        .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .zig_hash = "native-provider-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .direct = true,
        .dependencies = &.{},
        .artifact_revision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    };
    const lock: Lock = .{ .sdk_version = "0.4.0", .sdk_revision = "cccccccccccccccccccccccccccccccccccccccc", .sdk_source_path = "../sdk-0.4", .packages = &.{native} };
    try validateLock(lock);
    const after = try removeRoot(a, lock, native.name);
    try std.testing.expectEqualStrings("0.4.0", after.sdk_version);
    try std.testing.expectEqualStrings(lock.sdk_revision, after.sdk_revision);
    try std.testing.expectEqualStrings(lock.sdk_source_path, after.sdk_source_path);
    try std.testing.expectEqual(@as(usize, 0), after.packages.len);
    var invalid = native;
    invalid.kind = .zig_module;
    try std.testing.expectError(error.InvalidPackageLock, validateLock(.{ .sdk_version = "0.4.0", .packages = &.{invalid} }));
}

test "native artifact lock identities stay portable while host slots differ" {
    const source_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const windows = try hostArtifactRevision(std.testing.allocator, source_revision, "windows", "x86_64");
    defer std.testing.allocator.free(windows);
    const linux = try hostArtifactRevision(std.testing.allocator, source_revision, "linux", "x86_64");
    defer std.testing.allocator.free(linux);
    try std.testing.expectEqual(@as(usize, 40), windows.len);
    try std.testing.expectEqual(@as(usize, 40), linux.len);
    try std.testing.expect(!std.mem.eql(u8, windows, linux));
    try std.testing.expectError(error.InvalidArtifactRevision, hostArtifactRevision(std.testing.allocator, "local", "windows", "x86_64"));
}

test "official GitHub packages are stored without a repository pin, community sources keep theirs" {
    const official: OfficialPackageInfo = .{
        .name = "character",
        .module = "character",
        .summary = "",
        .repository = "https://github.com/zengyengine/character",
        .kind = .zig_module,
        .version = "0.1.0",
        .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .zig_hash = "character-0.1.0-nz3rAUQAAgB62d8rK2w2fthYVGBs44po71nyMlhfB3zN",
        .community = true,
    };
    try std.testing.expect(lockEntry(official).repository == null);
    var community = official;
    community.name = "weather-system";
    community.repository = "https://github.com/developer/weather-system";
    try std.testing.expectEqualStrings("https://github.com/developer/weather-system", lockEntry(community).repository.?);
    var local = official;
    local.community = false;
    try std.testing.expect(lockEntry(local).repository == null);
}
