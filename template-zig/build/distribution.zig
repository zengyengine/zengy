const std = @import("std");

pub const File = struct { source: std.Build.LazyPath, destination: []const u8 };

/// Install explicitly selected project, provider, and license files.
pub fn add(b: *std.Build, files: []const File, directories: []const struct { source: std.Build.LazyPath, destination: []const u8 }) void {
    for (files) |file| {
        if (!safePath(file.destination)) @panic("distribution destination must be a safe relative path");
        const install = b.addInstallFile(file.source, file.destination);
        b.getInstallStep().dependOn(&install.step);
    }
    for (directories) |directory| {
        if (!safePath(directory.destination)) @panic("distribution destination must be a safe relative path");
        const install = b.addInstallDirectory(.{ .source_dir = directory.source, .install_dir = .prefix, .install_subdir = directory.destination });
        b.getInstallStep().dependOn(&install.step);
    }
}

/// Reject absolute, traversal, hidden and platform-dependent output paths.
pub fn safePath(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or std.fs.path.isAbsolute(path)) return false;
    for (path) |c| if (c < 32 or c == 127 or c == '\\' or c == ':' or c == '"') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.') return false;
        if (std.mem.endsWith(u8, part, ".") or std.mem.endsWith(u8, part, " ")) return false;
    }
    return true;
}

test "distribution paths reject traversal and platform-dependent names" {
    try std.testing.expect(safePath("assets/sprites/player.png"));
    try std.testing.expect(!safePath("../outside.txt"));
    try std.testing.expect(!safePath("assets/.secret"));
    try std.testing.expect(!safePath("assets/drive:name"));
    try std.testing.expect(!safePath("assets\\player.png"));
    try std.testing.expect(!safePath("/tmp/outside"));
}
