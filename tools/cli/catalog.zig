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
    bundled: bool,
    commit: []const u8 = "",
    zig_hash: []const u8 = "",
    url: []const u8 = "",
};

pub const OFFICIAL_PACKAGES = [_]OfficialPackageInfo{
    .{ .name = "character", .module = "character", .summary = "Backend-neutral character controller", .repository = "https://github.com/zengyengine/character", .kind = .zig_module, .bundled = true },
    .{ .name = "navigation", .module = "navigation_recast", .summary = "Recast and Detour navigation provider", .repository = "https://github.com/zengyengine/navigation", .kind = .zig_module, .bundled = false },
    .{ .name = "physics-jolt", .module = "physics_jolt", .summary = "Jolt Physics backend", .repository = "https://github.com/zengyengine/physics-jolt", .kind = .native_plugin, .bundled = false },
    .{ .name = "scripting-python", .module = "scripting_python", .summary = "PocketPy scripting provider", .repository = "https://github.com/zengyengine/scripting-python", .kind = .runtime_provider, .bundled = true },
    .{ .name = "ui-markup", .module = "ui_markup", .summary = "Declarative UI frontend", .repository = "https://github.com/zengyengine/ui-markup", .kind = .zig_module, .bundled = true },
    .{ .name = "remote", .module = "remote", .summary = "Remote development and inspection", .repository = "https://github.com/zengyengine/remote", .kind = .zig_module, .bundled = true },
};

pub fn findOfficialPackage(name: []const u8) ?OfficialPackageInfo {
    for (OFFICIAL_PACKAGES) |pkg| {
        if (std.mem.eql(u8, pkg.name, name)) return pkg;
    }
    return null;
}

const Release = struct {
    version: []const u8,
    commit: []const u8,
    engine_version: []const u8,
    zig_hash: []const u8,
    url: []const u8,
    abi_version: ?u32 = null,
};

const RegistryPackage = struct {
    name: []const u8,
    repository: []const u8,
    module: []const u8,
    kind: []const u8,
    status: []const u8,
    releases: []const Release,
};

const Registry = struct {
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

/// Resolve a published compatible release. Strings in the result are owned by the caller's arena.
pub fn resolve(allocator: std.mem.Allocator, json: []const u8, info: OfficialPackageInfo) !OfficialPackageInfo {
    const registry = try std.json.parseFromSliceLeaky(Registry, allocator, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (registry.schema_version != 1) return error.UnsupportedRegistrySchema;
    var found: ?RegistryPackage = null;
    for (registry.packages) |entry| {
        if (!std.mem.eql(u8, entry.name, info.name)) continue;
        if (found != null) return error.DuplicateRegistryEntry;
        found = entry;
    }
    const entry = found orelse return error.PackageNotPublished;
    const kind = switch (info.kind) {
        .native_plugin => "native-plugin",
        .zig_module => "zig-module",
        .runtime_provider => "runtime-provider",
    };
    if (!std.mem.eql(u8, entry.repository, info.repository) or !std.mem.eql(u8, entry.module, info.module) or !std.mem.eql(u8, entry.kind, kind)) return error.InvalidRegistryEntry;
    if (!std.mem.eql(u8, entry.status, "available")) return error.PackageNotPublished;
    var i = entry.releases.len;
    while (i > 0) {
        i -= 1;
        const release = entry.releases[i];
        if (!std.mem.eql(u8, release.engine_version, engine_version)) continue;
        if (info.kind == .native_plugin and release.abi_version != 1) continue;
        if (!validCommit(release.commit) or !validHash(release.zig_hash)) return error.InvalidRegistryEntry;
        const expected_url = try std.fmt.allocPrint(allocator, "{s}/archive/{s}.tar.gz", .{ info.repository, release.commit });
        if (!std.mem.eql(u8, release.url, expected_url)) return error.InvalidRegistryEntry;
        var selected = info;
        selected.commit = release.commit;
        selected.zig_hash = release.zig_hash;
        selected.url = expected_url;
        return selected;
    }
    return error.NoCompatiblePackageRelease;
}

pub fn fetchRelease(allocator: std.mem.Allocator, io: std.Io, info: OfficialPackageInfo) !OfficialPackageInfo {
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "curl", "--fail", "--silent", "--show-error", "--location", "--max-time", "30", registry_url } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.RegistryDownloadFailed,
        else => return error.RegistryDownloadFailed,
    }
    return resolve(allocator, result.stdout, info);
}

test "registry package identities" {
    try std.testing.expect(findOfficialPackage("camera") == null);
    try std.testing.expectEqual(PackageKind.native_plugin, findOfficialPackage("physics-jolt").?.kind);
    try std.testing.expect(findOfficialPackage("scripting-python").?.bundled);
    try std.testing.expect(!findOfficialPackage("navigation").?.bundled);
}

test "registry refuses unpublished packages and incompatible schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pkg = findOfficialPackage("physics-jolt").?;
    try std.testing.expectError(error.PackageNotPublished, resolve(arena.allocator(), "{\"schema_version\":1,\"packages\":[]}", pkg));
    try std.testing.expectError(error.UnsupportedRegistrySchema, resolve(arena.allocator(), "{\"schema_version\":2,\"packages\":[]}", pkg));
}

test "registry accepts only the official immutable release URL and compatible ABI" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"schema_version":1,"packages":[{"name":"physics-jolt","repository":"https://github.com/zengyengine/physics-jolt","module":"physics_jolt","kind":"native-plugin","status":"available","releases":[{"version":"0.1.0","commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","engine_version":"0.3.0","zig_hash":"physics_jolt-0.1.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","url":"https://github.com/zengyengine/physics-jolt/archive/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.tar.gz","abi_version":1}]}]}
    ;
    const selected = try resolve(arena.allocator(), json, findOfficialPackage("physics-jolt").?);
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", selected.commit);
}
