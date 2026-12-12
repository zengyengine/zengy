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

/// Resolved stable `v<MAJOR>.<MINOR>.<PATCH>` tag entry from a repository's tag list.
pub const VersionTag = struct {
    version: std.SemanticVersion,
    tag: []const u8,
    commit: []const u8,

    /// Frees memory owned by this `VersionTag`.
    pub fn deinit(self: VersionTag, allocator: std.mem.Allocator) void {
        allocator.free(self.tag);
        allocator.free(self.commit);
    }
};

/// Frees a slice of `VersionTag` entries returned by `stableVersionTagsDescending` or `listVersionTagsDescending`.
pub fn freeVersionTags(allocator: std.mem.Allocator, tags: []const VersionTag) void {
    for (tags) |tag| tag.deinit(allocator);
    allocator.free(tags);
}

/// Lists every stable `v<MAJOR>.<MINOR>.<PATCH>` tag published by `repository`, sorted newest-first.
pub fn listVersionTagsDescending(allocator: std.mem.Allocator, io: std.Io, repository: []const u8) ![]VersionTag {
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "git", "ls-remote", "--tags", repository } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.CommunityRepositoryUnavailable,
        else => return error.CommunityRepositoryUnavailable,
    }
    return stableVersionTagsDescending(allocator, result.stdout);
}

/// Parses `git ls-remote --tags` output into stable `vX.Y.Z` tags sorted newest-first, preferring peeled `^{}`
/// commits for annotated tags and ignoring prereleases, build metadata, and non-version tags.
pub fn stableVersionTagsDescending(allocator: std.mem.Allocator, output: []const u8) ![]VersionTag {
    const Entry = struct {
        version: std.SemanticVersion,
        tag: []const u8,
        commit: []const u8,
        peeled: bool,
    };
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| {
            allocator.free(entry.tag);
            allocator.free(entry.commit);
        }
        entries.deinit(allocator);
    }
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const commit = line[0..tab];
        if (!isCommit(commit)) continue;
        const ref = line[tab + 1 ..];
        if (!std.mem.startsWith(u8, ref, "refs/tags/v")) continue;
        const raw_suffix = ref["refs/tags/v".len..];
        const is_peeled = std.mem.endsWith(u8, raw_suffix, "^{}");
        const suffix = if (is_peeled) raw_suffix[0 .. raw_suffix.len - 3] else raw_suffix;
        const version = std.SemanticVersion.parse(suffix) catch continue;
        if (version.pre != null or version.build != null) continue;

        var existing_index: ?usize = null;
        for (entries.items, 0..) |entry, idx| {
            if (std.SemanticVersion.order(entry.version, version) == .eq) {
                existing_index = idx;
                break;
            }
        }
        if (existing_index) |idx| {
            if (is_peeled or !entries.items[idx].peeled) {
                const commit_copy = try allocator.dupe(u8, commit);
                allocator.free(entries.items[idx].commit);
                entries.items[idx].commit = commit_copy;
                if (is_peeled) entries.items[idx].peeled = true;
            }
        } else {
            const tag = try std.fmt.allocPrint(allocator, "v{f}", .{version});
            errdefer allocator.free(tag);
            const commit_copy = try allocator.dupe(u8, commit);
            errdefer allocator.free(commit_copy);
            try entries.append(allocator, .{
                .version = version,
                .tag = tag,
                .commit = commit_copy,
                .peeled = is_peeled,
            });
        }
    }
    if (entries.items.len == 0) return error.CommunityTagNotFound;
    std.sort.pdq(Entry, entries.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.SemanticVersion.order(a.version, b.version) == .gt;
        }
    }.lessThan);
    const out = try allocator.alloc(VersionTag, entries.items.len);
    for (entries.items, out) |entry, *dst| {
        dst.* = .{ .version = entry.version, .tag = entry.tag, .commit = entry.commit };
    }
    entries.deinit(allocator);
    return out;
}

/// Returns the newest `v<MAJOR>.<MINOR>.<PATCH>` tag published by a GitHub repository.
pub fn latestVersionTag(allocator: std.mem.Allocator, io: std.Io, repository: []const u8) ![]const u8 {
    const tags = try listVersionTagsDescending(allocator, io, repository);
    defer freeVersionTags(allocator, tags);
    return allocator.dupe(u8, tags[0].tag);
}

/// Picks the highest stable `vX.Y.Z` tag from `git ls-remote --tags` output. Prereleases, peeled
/// `^{}` entries and tags that are not versions are ignored.
pub fn newestVersionTag(allocator: std.mem.Allocator, output: []const u8) ![]const u8 {
    const tags = try stableVersionTagsDescending(allocator, output);
    defer freeVersionTags(allocator, tags);
    return allocator.dupe(u8, tags[0].tag);
}

test "newest version tag ignores prereleases, peeled entries and non-version tags" {
    const output =
        "1111111111111111111111111111111111111111\trefs/tags/v0.1.0\n" ++
        "2222222222222222222222222222222222222222\trefs/tags/v0.1.0^{}\n" ++
        "3333333333333333333333333333333333333333\trefs/tags/v0.2.0\n" ++
        "4444444444444444444444444444444444444444\trefs/tags/v1.0.0-rc.1\n" ++
        "5555555555555555555555555555555555555555\trefs/tags/release-9\n";
    const tag = try newestVersionTag(std.testing.allocator, output);
    defer std.testing.allocator.free(tag);
    try std.testing.expectEqualStrings("v0.2.0", tag);
    try std.testing.expectError(error.CommunityTagNotFound, newestVersionTag(std.testing.allocator, "5555555555555555555555555555555555555555\trefs/tags/release-9\n"));
}

test "ZG-009 stableVersionTagsDescending sorts newest first, prefers peeled commits, and filters invalid entries" {
    const output =
        "1111111111111111111111111111111111111111\trefs/tags/v0.1.0\n" ++
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\trefs/tags/v0.1.0^{}\n" ++
        "2222222222222222222222222222222222222222\trefs/tags/v0.3.0\n" ++
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\trefs/tags/v0.2.0^{}\n" ++
        "3333333333333333333333333333333333333333\trefs/tags/v0.2.0\n" ++
        "4444444444444444444444444444444444444444\trefs/tags/v1.0.0-alpha.1\n" ++
        "5555555555555555555555555555555555555555\trefs/tags/v1.0.0+meta\n" ++
        "6666666666666666666666666666666666666666\trefs/tags/release-1\n";
    const tags = try stableVersionTagsDescending(std.testing.allocator, output);
    defer freeVersionTags(std.testing.allocator, tags);

    try std.testing.expectEqual(@as(usize, 3), tags.len);
    try std.testing.expectEqualStrings("v0.3.0", tags[0].tag);
    try std.testing.expectEqualStrings("2222222222222222222222222222222222222222", tags[0].commit);
    try std.testing.expectEqualStrings("v0.2.0", tags[1].tag);
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", tags[1].commit);
    try std.testing.expectEqualStrings("v0.1.0", tags[2].tag);
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", tags[2].commit);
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
