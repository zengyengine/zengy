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
};

pub const Lock = struct {
    schema_version: u32 = 1,
    sdk_version: []const u8 = engine_version,
    packages: []const LockEntry = &.{},
};

pub const lock_path = "zengy.lock.json";

fn lockEntry(package: OfficialPackageInfo) LockEntry {
    return .{ .name = package.name, .version = package.version, .module = package.module, .kind = package.kind, .commit = package.commit, .zig_hash = package.zig_hash, .direct = false, .dependencies = package.dependencies, .repository = if (package.community) package.repository else null, .local_path = package.local_path };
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
    if (lock.schema_version != 1 or !std.mem.eql(u8, lock.sdk_version, engine_version)) return error.IncompatiblePackageLock;
    if (lock.packages.len > 512) return error.PackageGraphTooLarge;
    for (lock.packages, 0..) |entry, index| {
        if (!validName(entry.name, '-') or !validName(entry.module, '_')) return error.InvalidPackageLock;
        if (entry.local_path) |path| {
            if (!validLocalPath(path) or entry.repository != null or entry.commit.len != 0 or entry.zig_hash.len != 0) return error.InvalidPackageLock;
        } else if (!validCommit(entry.commit) or !validHash(entry.zig_hash)) return error.InvalidPackageLock;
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
                found = true;
                break;
            }
            if (std.mem.eql(u8, entry.module, candidate.module)) return error.PackageModuleConflict;
        }
        if (!found) try entries.append(allocator, candidate);
    }
    const result: Lock = .{ .packages = entries.items };
    try validateLock(result);
    return result;
}

/// Explicitly requested roots are distinct from packages selected only as dependencies.
pub fn markDirect(allocator: std.mem.Allocator, lock: Lock, name: []const u8) !Lock {
    const entries = try allocator.dupe(LockEntry, lock.packages);
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            entry.direct = true;
            return .{ .packages = entries };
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
    const result: Lock = .{ .packages = entries.items };
    try validateLock(result);
    return result;
}

/// Reconstruct an official source identity from the lock without consulting the registry.
pub fn packageFromLock(allocator: std.mem.Allocator, entry: LockEntry) !OfficialPackageInfo {
    if (!validName(entry.name, '-') or !validName(entry.module, '_')) return error.InvalidPackageLock;
    if (entry.local_path) |path| {
        if (!validLocalPath(path) or entry.repository != null or entry.commit.len != 0 or entry.zig_hash.len != 0) return error.InvalidPackageLock;
        return .{ .name = entry.name, .module = entry.module, .summary = "", .repository = "", .kind = entry.kind, .version = entry.version, .dependencies = entry.dependencies orelse &.{}, .local_path = path };
    }
    if (!validCommit(entry.commit) or !validHash(entry.zig_hash)) return error.InvalidPackageLock;
    const repo = entry.repository orelse try std.fmt.allocPrint(allocator, "https://github.com/zengyengine/{s}", .{entry.name});
    if (!@import("community_source.zig").isRepository(repo)) return error.InvalidPackageLock;
    return .{
        .name = entry.name, .module = entry.module, .summary = "", .repository = repo,
        .kind = entry.kind, .version = entry.version, .commit = entry.commit,
        .zig_hash = entry.zig_hash, .dependencies = entry.dependencies orelse &.{},
        .community = entry.repository != null,
        .url = try std.fmt.allocPrint(allocator, "{s}/archive/{s}.tar.gz", .{ repo, entry.commit }),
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
