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
    commit: []const u8 = "",
    zig_hash: []const u8 = "",
    url: []const u8 = "",
};

const Release = struct {
    version: []const u8,
    commit: []const u8,
    engine_version: []const u8,
    zig_hash: []const u8,
    url: []const u8,
    abi_version: ?u32 = null,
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
        if (!validName(entry.name, '-') or !validName(entry.module, '_')) return error.InvalidRegistryEntry;
        const expected = try std.fmt.allocPrint(allocator, "https://github.com/zengyengine/{s}", .{entry.name});
        if (!std.mem.eql(u8, entry.repository, expected)) return error.InvalidRegistryEntry;
        _ = try parseKind(entry.kind);
        for (registry.packages[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, entry.name)) return error.DuplicateRegistryEntry;
        }
    }
    return registry;
}

/// Resolve a published compatible release without a compiled-in package allowlist.
pub fn resolve(allocator: std.mem.Allocator, json: []const u8, name: []const u8) !OfficialPackageInfo {
    if (!validName(name, '-')) return error.InvalidPackageName;
    const registry = try parse(allocator, json);
    var found: ?RegistryPackage = null;
    for (registry.packages) |entry| {
        if (std.mem.eql(u8, entry.name, name)) found = entry;
    }
    const entry = found orelse return error.PackageNotPublished;
    const info: OfficialPackageInfo = .{
        .name = entry.name,
        .module = entry.module,
        .summary = entry.description,
        .repository = entry.repository,
        .kind = try parseKind(entry.kind),
    };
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
