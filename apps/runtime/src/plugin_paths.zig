//! Explicit native plugin selection. Installed libraries are never activated by directory discovery.
const std = @import("std");

pub fn isSharedLibName(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".so") or
        std.mem.endsWith(u8, name, ".dll") or
        std.mem.endsWith(u8, name, ".dylib");
}

/// Validate registry identities before using them as directory components.
pub fn isPackageName(name: []const u8) bool {
    if (name.len == 0 or name.len > 80 or name[0] < 'a' or name[0] > 'z') return false;
    for (name) |c| if (!(c >= 'a' and c <= 'z') and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

pub const PackageSelection = struct { name: []const u8, revision: ?[]const u8 };

pub fn parsePackageSelection(spec: []const u8) !PackageSelection {
    if (std.mem.indexOfScalar(u8, spec, '@')) |at| {
        const name = spec[0..at];
        const revision = spec[at + 1 ..];
        if (!isPackageName(name) or !isRevision(revision)) return error.InvalidPluginPackageName;
        return .{ .name = name, .revision = revision };
    }
    if (!isPackageName(spec)) return error.InvalidPluginPackageName;
    return .{ .name = spec, .revision = null };
}

fn isRevision(revision: []const u8) bool {
    if (std.mem.eql(u8, revision, "local")) return true;
    if (revision.len != 40) return false;
    for (revision) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// An installed entry identifies one immutable revision or editable local
/// source slot, followed by exactly one shared-library basename.
pub fn isInstalledEntry(entry: []const u8) bool {
    const separator = std.mem.indexOfScalar(u8, entry, '/') orelse return false;
    if (!isRevision(entry[0..separator])) return false;
    const name = entry[separator + 1 ..];
    if (!isSharedLibName(name)) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

/// Canonical paths must be resolved by the caller before planning. Preserve manifest order.
pub fn planLoadOrder(arena: std.mem.Allocator, explicit: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (explicit) |path| {
        if (!isSharedLibName(path)) return error.InvalidPluginLibrary;
        const gop = try seen.getOrPut(arena, path);
        if (!gop.found_existing) try out.append(arena, path);
    }
    return out.items;
}

test "load order uses only explicitly selected library paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plan = try planLoadOrder(arena, &.{ "libs/zeta.so", "libs/alpha.dll", "libs/zeta.so" });
    try std.testing.expectEqual(@as(usize, 2), plan.len);
    try std.testing.expectEqualStrings("libs/zeta.so", plan[0]);
    try std.testing.expectEqualStrings("libs/alpha.dll", plan[1]);
    try std.testing.expectEqual(@as(usize, 0), (try planLoadOrder(arena, &.{})).len);
    try std.testing.expectError(error.InvalidPluginLibrary, planLoadOrder(arena, &.{"unknown-package"}));
}

test "installed package entries reject traversal and malformed revisions" {
    try std.testing.expect(isPackageName("physics-jolt"));
    try std.testing.expect(!isPackageName("../other"));
    try std.testing.expect(!isPackageName(""));
    try std.testing.expect(isInstalledEntry("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/libsolver.so"));
    try std.testing.expect(!isInstalledEntry("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/../libsolver.so"));
    try std.testing.expect(!isInstalledEntry("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/folder\\libsolver.dll"));
    try std.testing.expect(!isInstalledEntry("main/libsolver.so"));
}

test "explicit revision selection rejects malformed package paths" {
    const pinned = try parsePackageSelection("solver@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    try std.testing.expectEqualStrings("solver", pinned.name);
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", pinned.revision.?);
    try std.testing.expectError(error.InvalidPluginPackageName, parsePackageSelection("solver@main"));
    try std.testing.expectError(error.InvalidPluginPackageName, parsePackageSelection("../solver@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
}

test "local native plugin selection uses a dedicated safe slot" {
    const selection = try parsePackageSelection("solver@local");
    try std.testing.expectEqualStrings("local", selection.revision.?);
    try std.testing.expect(isInstalledEntry("local/libsolver.so"));
    try std.testing.expect(!isInstalledEntry("local/../libsolver.so"));
    try std.testing.expect(!isInstalledEntry("local/other/libsolver.so"));
    try std.testing.expectError(error.InvalidPluginPackageName, parsePackageSelection("solver@local/../other"));
}
