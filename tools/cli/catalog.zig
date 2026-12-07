//! Official package identities and registry release resolution.
const std = @import("std");

pub const PackageKind = enum { native_plugin, zig_module, runtime_provider };
pub const engine_version = "0.3.0";
pub const registry_url = "https://raw.githubusercontent.com/zengyengine/registry/main/registry.json";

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

const Release = struct {
    version: []const u8,
    commit: []const u8,
    engine_version: []const u8,
    zig_hash: []const u8,
    url: []const u8,
    abi_version: ?u32 = null,
    dependencies: []const Requirement = &.{},
};

pub const RegistryPackage = struct {
    name: []const u8,
    repository: []const u8,
    module: []const u8,
    kind: []const u8,
    description: []const u8 = "",
    status: []const u8,
    releases: []const Release,
};

pub const Registry = struct {
    schema_version: u32,
    packages: []const RegistryPackage,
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

fn parseKind(kind: []const u8) !PackageKind {
    if (std.mem.eql(u8, kind, "native-plugin")) return .native_plugin;
    if (std.mem.eql(u8, kind, "zig-module")) return .zig_module;
    if (std.mem.eql(u8, kind, "runtime-provider")) return .runtime_provider;
    return error.UnsupportedPackageKind;
}

pub fn parse(allocator: std.mem.Allocator, json: []const u8) !Registry {
    const registry = try std.json.parseFromSliceLeaky(Registry, allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (registry.schema_version != 1) return error.UnsupportedRegistrySchema;
    for (registry.packages, 0..) |entry, index| {
        if (!validName(entry.name, '-') or !validName(entry.module, '_') or std.mem.eql(u8, entry.module, "zengy")) return error.InvalidRegistryEntry;
        const expected = try std.fmt.allocPrint(allocator, "https://github.com/zengyengine/{s}", .{entry.name});
        if (!std.mem.eql(u8, entry.repository, expected)) return error.InvalidRegistryEntry;
        _ = try parseKind(entry.kind);
        for (registry.packages[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, entry.name)) return error.DuplicateRegistryEntry;
        }
    }
    return registry;
}

/// Select a compatible published release from one registry snapshot.
fn selectRelease(allocator: std.mem.Allocator, registry: Registry, name: []const u8, version: ?[]const u8) !OfficialPackageInfo {
    if (!validName(name, '-')) return error.InvalidPackageName;
    if (version) |v| _ = std.SemanticVersion.parse(v) catch return error.InvalidPackageVersion;
    var found: ?RegistryPackage = null;
    for (registry.packages) |entry| {
        if (std.mem.eql(u8, entry.name, name)) found = entry;
    }
    const entry = found orelse return error.PackageNotPublished;
    if (!std.mem.eql(u8, entry.status, "available")) return error.PackageNotPublished;
    const kind = try parseKind(entry.kind);
    var best: ?Release = null;
    for (entry.releases) |release| {
        if (!std.mem.eql(u8, release.engine_version, engine_version)) continue;
        if (kind == .native_plugin and release.abi_version != 1) continue;
        if (version) |v| {
            if (!std.mem.eql(u8, v, release.version)) continue;
        }
        const parsed = std.SemanticVersion.parse(release.version) catch return error.InvalidRegistryEntry;
        // Unqualified requests select stable versions; prereleases require an exact version.
        if (version == null and parsed.pre != null) continue;
        if (best) |previous| {
            const previous_version = try std.SemanticVersion.parse(previous.version);
            if (parsed.order(previous_version) != .gt) continue;
        }
        best = release;
    }
    const release = best orelse return error.NoCompatiblePackageRelease;
    if (!validCommit(release.commit) or !validHash(release.zig_hash)) return error.InvalidRegistryEntry;
    const expected_url = try std.fmt.allocPrint(allocator, "{s}/archive/{s}.tar.gz", .{ entry.repository, release.commit });
    if (!std.mem.eql(u8, release.url, expected_url)) return error.InvalidRegistryEntry;
    for (release.dependencies, 0..) |dependency, index| {
        if (!validName(dependency.name, '-')) return error.InvalidRegistryEntry;
        _ = std.SemanticVersion.parse(dependency.version) catch return error.InvalidRegistryEntry;
        for (release.dependencies[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, dependency.name)) return error.DuplicatePackageDependency;
        }
    }
    return .{
        .name = entry.name,
        .module = entry.module,
        .summary = entry.description,
        .repository = entry.repository,
        .kind = kind,
        .version = release.version,
        .dependencies = release.dependencies,
        .commit = release.commit,
        .zig_hash = release.zig_hash,
        .url = expected_url,
    };
}

pub fn resolve(allocator: std.mem.Allocator, json: []const u8, name: []const u8) !OfficialPackageInfo {
    return selectRelease(allocator, try parse(allocator, json), name, null);
}

const Request = struct { name: []const u8, version: ?[]const u8 };

fn parseRequest(spec: []const u8) !Request {
    if (std.mem.indexOfScalar(u8, spec, '@')) |at| {
        const version = spec[at + 1 ..];
        _ = std.SemanticVersion.parse(version) catch return error.InvalidPackageVersion;
        if (!validName(spec[0..at], '-')) return error.InvalidPackageName;
        return .{ .name = spec[0..at], .version = version };
    }
    if (!validName(spec, '-')) return error.InvalidPackageName;
    return .{ .name = spec, .version = null };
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

const Planner = struct {
    allocator: std.mem.Allocator,
    registry: Registry,
    locked: Lock = .{},
    visiting: std.StringHashMapUnmanaged(void) = .empty,
    selected: std.ArrayList(OfficialPackageInfo) = .empty,

    fn visit(self: *Planner, request: Request, depth: usize) !void {
        if (depth > 128 or self.selected.items.len >= 512) return error.PackageGraphTooLarge;
        if (self.visiting.contains(request.name)) return error.PackageDependencyCycle;
        for (self.selected.items) |package| {
            if (!std.mem.eql(u8, package.name, request.name)) continue;
            if (request.version) |version| {
                if (!std.mem.eql(u8, package.version, version)) return error.PackageVersionConflict;
            }
            return;
        }
        var requested_version = request.version;
        var pinned: ?LockEntry = null;
        for (self.locked.packages) |entry| {
            if (!std.mem.eql(u8, entry.name, request.name)) continue;
            if (requested_version) |v| {
                if (!std.mem.eql(u8, v, entry.version)) return error.PackageLockConflict;
            }
            requested_version = entry.version;
            pinned = entry;
            break;
        }
        const package = try selectRelease(self.allocator, self.registry, request.name, requested_version);
        if (pinned) |entry| {
            if (!sameEntry(entry, lockEntry(package))) return error.PackageLockConflict;
        }
        try self.visiting.put(self.allocator, package.name, {});
        defer _ = self.visiting.remove(package.name);
        for (package.dependencies) |dependency| {
            try self.visit(.{ .name = dependency.name, .version = dependency.version }, depth + 1);
        }
        for (self.selected.items) |previous| {
            if (std.mem.eql(u8, previous.module, package.module)) return error.PackageModuleConflict;
        }
        try self.selected.append(self.allocator, package);
    }
};

/// Dependencies precede their dependents. A single version per package is supported.
/// Exact constraints are intentional: incompatible graphs fail rather than silently replacing modules.
/// The caller owns an arena for the returned plan.
pub fn resolvePlan(allocator: std.mem.Allocator, json: []const u8, spec: []const u8) ![]const OfficialPackageInfo {
    return resolveLockedPlan(allocator, json, spec, .{});
}

pub fn resolveLockedPlan(allocator: std.mem.Allocator, json: []const u8, spec: []const u8, lock: Lock) ![]const OfficialPackageInfo {
    try validateLock(lock);
    var planner: Planner = .{ .allocator = allocator, .registry = try parse(allocator, json), .locked = lock };
    try planner.visit(try parseRequest(spec), 0);
    _ = try mergeLock(allocator, lock, planner.selected.items);
    return planner.selected.items;
}

fn download(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--proto-redir", "=https", "--max-time", "30", "--max-filesize", "2097152", registry_url } });
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.RegistryDownloadFailed,
        else => return error.RegistryDownloadFailed,
    }
    if (result.stdout.len > 2 * 1024 * 1024) return error.RegistryTooLarge;
    return result.stdout;
}

pub fn fetchRelease(allocator: std.mem.Allocator, io: std.Io, name: []const u8) !OfficialPackageInfo {
    const json = try download(allocator, io);
    defer allocator.free(json);
    return resolve(allocator, json, name);
}

pub fn fetchPlan(allocator: std.mem.Allocator, io: std.Io, spec: []const u8, lock: Lock) ![]const OfficialPackageInfo {
    const json = try download(allocator, io);
    defer allocator.free(json);
    return resolveLockedPlan(allocator, json, spec, lock);
}

pub fn fetchRegistry(allocator: std.mem.Allocator, io: std.Io) !Registry {
    const json = try download(allocator, io);
    defer allocator.free(json);
    return parse(allocator, json);
}

test "registry rejects unknown packages and incompatible schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.PackageNotPublished, resolve(arena.allocator(), "{\"schema_version\":1,\"packages\":[]}", "new-extension"));
    try std.testing.expectError(error.UnsupportedRegistrySchema, resolve(arena.allocator(), "{\"schema_version\":2,\"packages\":[]}", "new-extension"));
}

test "registry resolves a previously unknown package without changing the CLI" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"schema_version":1,"packages":[{"name":"new-extension","repository":"https://github.com/zengyengine/new-extension","module":"new_extension","kind":"zig-module","status":"available","releases":[{"version":"0.1.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"new_extension-0.1.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/new-extension/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz"}]}]}
    ;
    const selected = try resolve(arena.allocator(), json, "new-extension");
    try std.testing.expectEqualStrings("new_extension", selected.module);
    try std.testing.expectEqual(PackageKind.zig_module, selected.kind);
}

test "registry rejects nonofficial repository identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"schema_version":1,"packages":[{"name":"new-extension","repository":"https://github.com/other/new-extension","module":"new_extension","kind":"zig-module","status":"available","releases":[]}]}
    ;
    try std.testing.expectError(error.InvalidRegistryEntry, parse(arena.allocator(), json));
}

test "dependency plan is ordered and deduplicated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"schema_version":1,"packages":[{"name":"root","repository":"https://github.com/zengyengine/root","module":"root","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"root-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/root/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[{"name":"left","version":"1.0.0"},{"name":"right","version":"1.0.0"}]}]},{"name":"left","repository":"https://github.com/zengyengine/left","module":"left","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"left-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/left/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[{"name":"shared","version":"1.0.0"}]}]},{"name":"right","repository":"https://github.com/zengyengine/right","module":"right","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"right-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/right/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[{"name":"shared","version":"1.0.0"}]}]},{"name":"shared","repository":"https://github.com/zengyengine/shared","module":"shared","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"shared-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/shared/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[]},{"version":"2.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"shared-2.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/shared/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[]}]}]}
    ;
    const plan = try resolvePlan(arena.allocator(), json, "root@1.0.0");
    try std.testing.expectEqual(@as(usize, 4), plan.len);
    try std.testing.expectEqualStrings("shared", plan[0].name);
    try std.testing.expectEqualStrings("1.0.0", plan[0].version);
    try std.testing.expectEqualStrings("root", plan[3].name);
}

test "dependency cycle is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"schema_version":1,"packages":[{"name":"alpha","repository":"https://github.com/zengyengine/alpha","module":"alpha","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"alpha-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/alpha/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[{"name":"beta","version":"1.0.0"}]}]},{"name":"beta","repository":"https://github.com/zengyengine/beta","module":"beta","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"beta-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/beta/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[{"name":"alpha","version":"1.0.0"}]}]}]}
    ;
    try std.testing.expectError(error.PackageDependencyCycle, resolvePlan(arena.allocator(), json, "alpha"));
}

test "conflicting exact dependencies fail before installing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"schema_version":1,"packages":[{"name":"root","repository":"https://github.com/zengyengine/root","module":"root","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"root-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/root/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[{"name":"left","version":"1.0.0"},{"name":"right","version":"1.0.0"}]}]},{"name":"left","repository":"https://github.com/zengyengine/left","module":"left","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"left-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/left/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[{"name":"shared","version":"1.0.0"}]}]},{"name":"right","repository":"https://github.com/zengyengine/right","module":"right","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"right-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/right/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[{"name":"shared","version":"2.0.0"}]}]},{"name":"shared","repository":"https://github.com/zengyengine/shared","module":"shared","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"shared-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/shared/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[]},{"version":"2.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"shared-2.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/shared/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[]}]}]}
    ;
    try std.testing.expectError(error.PackageVersionConflict, resolvePlan(arena.allocator(), json, "root"));
}

test "latest stable version does not depend on registry order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"schema_version":1,"packages":[{"name":"root","repository":"https://github.com/zengyengine/root","module":"root","kind":"zig-module","status":"available","releases":[{"version":"2.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"root-2.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/root/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[]},{"version":"3.0.0-rc.1","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"root-3.0.0-rc.1-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/root/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[]},{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"root-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/root/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","dependencies":[]}]}]}
    ;
    const plan = try resolvePlan(arena.allocator(), json, "root");
    try std.testing.expectEqualStrings("2.0.0", plan[0].version);
    const exact = try resolvePlan(arena.allocator(), json, "root@3.0.0-rc.1");
    try std.testing.expectEqualStrings("3.0.0-rc.1", exact[0].version);
}

test "existing lock pins version and immutable identity across installs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const json =
        \\{"schema_version":1,"packages":[{"name":"root","repository":"https://github.com/zengyengine/root","module":"root","kind":"zig-module","status":"available","releases":[{"version":"1.0.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"root-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/root/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz"},{"version":"2.0.0","commit":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","engine_version":"0.3.0","zig_hash":"root-2.0.0-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","url":"https://github.com/zengyengine/root/archive/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.tar.gz"}]}]}
    ;
    const first = try resolvePlan(allocator, json, "root@1.0.0");
    const lock = try mergeLock(allocator, .{}, first);
    const again = try resolveLockedPlan(allocator, json, "root", lock);
    try std.testing.expectEqualStrings("1.0.0", again[0].version);
    try std.testing.expectError(error.PackageLockConflict, resolveLockedPlan(allocator, json, "root@2.0.0", lock));
    var changed = lock.packages[0];
    changed.commit = "cccccccccccccccccccccccccccccccccccccccc";
    try std.testing.expectError(error.PackageLockConflict, resolveLockedPlan(allocator, json, "root", .{ .packages = &.{changed} }));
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
