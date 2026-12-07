//! Strict GitHub package source identities. No shell interpolation or mutable branch pins.
const std = @import("std");
const prefix = "https://github.com/";

pub const Source = struct { repository: []const u8, reference: []const u8 };

fn validSegment(value: []const u8, repo: bool) bool {
    if (value.len == 0 or value.len > 100 or !std.ascii.isAlphanumeric(value[0])) return false;
    for (value) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and !(repo and (c == '_' or c == '.'))) return false;
    }
    return true;
}

pub fn isRepository(repository: []const u8) bool {
    if (!std.mem.startsWith(u8, repository, prefix)) return false;
    const path = repository[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return false;
    return validSegment(path[0..slash], false) and validSegment(path[slash + 1 ..], true) and
        !std.mem.endsWith(u8, path, ".git");
}

pub fn isCommit(value: []const u8) bool {
    if (value.len != 40) return false;
    for (value) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub fn parse(allocator: std.mem.Allocator, spec: []const u8) !Source {
    const at = std.mem.lastIndexOfScalar(u8, spec, '@') orelse return error.CommunityReferenceRequired;
    const reference = spec[at + 1 ..];
    if (reference.len == 0 or reference.len > 128 or !std.ascii.isAlphanumeric(reference[0])) return error.InvalidCommunityReference;
    for (reference) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidCommunityReference;
    }
    const raw = spec[0..at];
    const no_suffix = if (std.mem.endsWith(u8, raw, ".git")) raw[0 .. raw.len - 4] else raw;
    const repository = if (std.mem.startsWith(u8, no_suffix, prefix))
        try allocator.dupe(u8, no_suffix)
    else
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, no_suffix });
    errdefer allocator.free(repository);
    if (!isRepository(repository)) return error.InvalidCommunityRepository;
    return .{ .repository = repository, .reference = reference };
}

/// Resolve a tag to its commit, preferring the peeled annotated-tag target.
pub fn resolveTagOutput(output: []const u8, tag: []const u8) ![]const u8 {
    var base: ?[]const u8 = null;
    var peeled: ?[]const u8 = null;
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidGitReference;
        const commit = line[0..tab];
        const ref = line[tab + 1 ..];
        if (!isCommit(commit) or !std.mem.startsWith(u8, ref, "refs/tags/")) return error.InvalidGitReference;
        const suffix = ref["refs/tags/".len..];
        if (std.mem.eql(u8, suffix, tag)) {
            if (base != null) return error.InvalidGitReference;
            base = commit;
        } else if (std.mem.endsWith(u8, suffix, "^{}") and std.mem.eql(u8, suffix[0 .. suffix.len - 3], tag)) {
            if (peeled != null) return error.InvalidGitReference;
            peeled = commit;
        } else return error.InvalidGitReference;
    }
    return peeled orelse base orelse error.CommunityTagNotFound;
}

pub fn resolveCommit(allocator: std.mem.Allocator, io: std.Io, source: Source) ![]const u8 {
    if (isCommit(source.reference)) return allocator.dupe(u8, source.reference);
    const tag = try std.fmt.allocPrint(allocator, "refs/tags/{s}", .{source.reference});
    defer allocator.free(tag);
    const peeled_tag = try std.fmt.allocPrint(allocator, "{s}^{{}}", .{tag});
    defer allocator.free(peeled_tag);
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "git", "ls-remote", "--exit-code", source.repository, tag, peeled_tag } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.CommunityTagNotFound,
        else => return error.CommunityTagNotFound,
    }
    return allocator.dupe(u8, try resolveTagOutput(result.stdout, source.reference));
}

test "community source accepts only explicit GitHub tags or commits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try parse(a, "developer/weather-system@v1.2.0");
    try std.testing.expectEqualStrings("https://github.com/developer/weather-system", source.repository);
    try std.testing.expectEqualStrings("v1.2.0", source.reference);
    try std.testing.expectError(error.CommunityReferenceRequired, parse(a, "developer/weather-system"));
    try std.testing.expectError(error.InvalidCommunityReference, parse(a, "developer/weather@v1;touch"));
    try std.testing.expectError(error.InvalidCommunityRepository, parse(a, "https://other.example/developer/weather@v1"));
    try std.testing.expectError(error.InvalidCommunityRepository, parse(a, "developer/../weather@v1"));
    const output = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\trefs/tags/v1\nbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\trefs/tags/v1^{}\n";
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", try resolveTagOutput(output, "v1"));
}
