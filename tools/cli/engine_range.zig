//! Engine version ranges for package manifests.
//!
//! A package declares the SDK versions it supports in `zengy.toml`:
//!
//! ```toml
//! engine = "^0.4.0"            # >=0.4.0 <0.5.0
//! engine = "^1.3.0"            # >=1.3.0 <2.0.0
//! engine = "~1.4.0"            # >=1.4.0 <1.5.0
//! engine = ">=1.2.0, <2.0.0"   # comma-separated comparators must all hold
//! engine = "=0.4.0"            # exactly this version
//! engine = "0.4.0"             # no operator: same as "^0.4.0" (Cargo semantics)
//! ```
//!
//! Before 1.0 the minor version is the breaking boundary, so `^0.4.0` accepts 0.4.x but not 0.5.0.
//! From 1.0 on the major version is the boundary. Pre-release versions only match a range that
//! names the same `major.minor.patch` with a pre-release tag itself.

const std = @import("std");

/// Errors produced while parsing a range.
pub const Error = error{InvalidEngineRange};

const Operator = enum { caret, tilde, ge, gt, le, lt, eq };

const Comparator = struct {
    op: Operator,
    version: std.SemanticVersion,
};

fn parseComparator(text: []const u8) Error!Comparator {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return error.InvalidEngineRange;
    var op: Operator = .caret;
    var rest = trimmed;
    const table = [_]struct { prefix: []const u8, op: Operator }{
        .{ .prefix = ">=", .op = .ge },
        .{ .prefix = "<=", .op = .le },
        .{ .prefix = ">", .op = .gt },
        .{ .prefix = "<", .op = .lt },
        .{ .prefix = "=", .op = .eq },
        .{ .prefix = "^", .op = .caret },
        .{ .prefix = "~", .op = .tilde },
    };
    for (table) |entry| {
        if (std.mem.startsWith(u8, trimmed, entry.prefix)) {
            op = entry.op;
            rest = trimmed[entry.prefix.len..];
            break;
        }
    }
    rest = std.mem.trim(u8, rest, " \t");
    const version = std.SemanticVersion.parse(rest) catch return error.InvalidEngineRange;
    return .{ .op = op, .version = version };
}

fn holds(c: Comparator, version: std.SemanticVersion) bool {
    const order = std.SemanticVersion.order;
    return switch (c.op) {
        .eq => order(version, c.version) == .eq,
        .ge => order(version, c.version) != .lt,
        .gt => order(version, c.version) == .gt,
        .le => order(version, c.version) != .gt,
        .lt => order(version, c.version) == .lt,
        .caret => blk: {
            if (order(version, c.version) == .lt) break :blk false;
            if (c.version.major > 0) break :blk version.major == c.version.major;
            if (c.version.minor > 0) break :blk version.major == 0 and version.minor == c.version.minor;
            break :blk version.major == 0 and version.minor == 0 and version.patch == c.version.patch;
        },
        .tilde => order(version, c.version) != .lt and
            version.major == c.version.major and
            version.minor == c.version.minor,
    };
}

fn sameCore(a: std.SemanticVersion, b: std.SemanticVersion) bool {
    return a.major == b.major and a.minor == b.minor and a.patch == b.patch;
}

/// Checks that `range` is a valid engine range without matching it against a version.
pub fn validate(range: []const u8) Error!void {
    var it = std.mem.splitScalar(u8, range, ',');
    var count: usize = 0;
    while (it.next()) |part| : (count += 1) _ = try parseComparator(part);
    if (count == 0) return error.InvalidEngineRange;
}

/// Returns whether `version` (a full semantic version such as the lock's `sdk_version`) satisfies `range`.
pub fn satisfies(range: []const u8, version: []const u8) Error!bool {
    const target = std.SemanticVersion.parse(version) catch return error.InvalidEngineRange;
    var it = std.mem.splitScalar(u8, range, ',');
    var count: usize = 0;
    var all = true;
    var prerelease_named = false;
    while (it.next()) |part| : (count += 1) {
        const c = try parseComparator(part);
        if (!holds(c, target)) all = false;
        if (c.version.pre != null and sameCore(c.version, target)) prerelease_named = true;
    }
    if (count == 0) return error.InvalidEngineRange;
    if (target.pre != null and !prerelease_named) return false;
    return all;
}

test "bare versions behave like caret ranges" {
    try std.testing.expect(try satisfies("0.4.0", "0.4.0"));
    try std.testing.expect(try satisfies("0.4.0", "0.4.7"));
    try std.testing.expect(!try satisfies("0.4.0", "0.5.0"));
    try std.testing.expect(!try satisfies("0.4.1", "0.4.0"));
    try std.testing.expect(!try satisfies("0.3.0", "0.4.0"));
}

test "caret uses the minor as the boundary before 1.0 and the major after" {
    try std.testing.expect(try satisfies("^0.4.0", "0.4.9"));
    try std.testing.expect(!try satisfies("^0.4.0", "0.5.0"));
    try std.testing.expect(try satisfies("^0.0.3", "0.0.3"));
    try std.testing.expect(!try satisfies("^0.0.3", "0.0.4"));
    try std.testing.expect(try satisfies("^1.3.0", "1.3.0"));
    try std.testing.expect(try satisfies("^1.3.0", "1.99.2"));
    try std.testing.expect(!try satisfies("^1.3.0", "1.2.9"));
    try std.testing.expect(!try satisfies("^1.3.0", "2.0.0"));
}

test "tilde stays within the minor" {
    try std.testing.expect(try satisfies("~1.4.0", "1.4.8"));
    try std.testing.expect(!try satisfies("~1.4.0", "1.5.0"));
    try std.testing.expect(!try satisfies("~1.4.2", "1.4.1"));
}

test "comparison operators and comma-separated combinations" {
    try std.testing.expect(try satisfies(">=1.2.0", "3.0.0"));
    try std.testing.expect(!try satisfies(">1.2.0", "1.2.0"));
    try std.testing.expect(try satisfies("<=1.2.0", "1.2.0"));
    try std.testing.expect(!try satisfies("<1.2.0", "1.2.0"));
    try std.testing.expect(try satisfies("=0.4.0", "0.4.0"));
    try std.testing.expect(!try satisfies("=0.4.0", "0.4.1"));
    try std.testing.expect(try satisfies(">=1.2.0, <2.0.0", "1.9.0"));
    try std.testing.expect(!try satisfies(">=1.2.0, <2.0.0", "2.0.0"));
    try std.testing.expect(try satisfies(" >= 0.4.0 ,< 0.6.0 ", "0.5.3"));
}

test "pre-releases only match a range that names them" {
    try std.testing.expect(!try satisfies("^0.4.0", "0.4.1-rc.1"));
    try std.testing.expect(!try satisfies(">=0.4.0", "0.5.0-rc.1"));
    try std.testing.expect(try satisfies("=0.5.0-rc.1", "0.5.0-rc.1"));
    try std.testing.expect(try satisfies(">=0.5.0-rc.1, <0.6.0", "0.5.0-rc.2"));
}

test "invalid ranges are rejected" {
    const bad = [_][]const u8{ "", " ", ",", "^", "^0.4", "x.y.z", ">=", "0.4.0,", "0.4.0 || 0.5.0", "^^0.4.0", "0.4.x" };
    for (bad) |range| try std.testing.expectError(error.InvalidEngineRange, validate(range));
    try validate("^0.4.0");
    try std.testing.expectError(error.InvalidEngineRange, satisfies("^0.4.0", "not-a-version"));
}

test "ZG-006 maximum representable version components do not overflow in caret, tilde, or compound ranges" {
    const max = std.math.maxInt(usize);
    var range_buf: [128]u8 = undefined;
    var ver_buf: [128]u8 = undefined;

    const caret_patch = try std.fmt.bufPrint(&range_buf, "^0.0.{d}", .{max});
    try std.testing.expect(try satisfies(caret_patch, caret_patch[1..]));
    try std.testing.expect(!try satisfies(caret_patch, "0.0.0"));
    try std.testing.expect(try satisfies(caret_patch[1..], caret_patch[1..]));

    const caret_minor = try std.fmt.bufPrint(&range_buf, "^0.{d}.0", .{max});
    try std.testing.expect(try satisfies(caret_minor, caret_minor[1..]));
    const caret_minor_match = try std.fmt.bufPrint(&ver_buf, "0.{d}.9", .{max});
    try std.testing.expect(try satisfies(caret_minor, caret_minor_match));
    try std.testing.expect(!try satisfies(caret_minor, "0.4.0"));

    const caret_major = try std.fmt.bufPrint(&range_buf, "^{d}.0.0", .{max});
    try std.testing.expect(try satisfies(caret_major, caret_major[1..]));
    const caret_major_match = try std.fmt.bufPrint(&ver_buf, "{d}.5.2", .{max});
    try std.testing.expect(try satisfies(caret_major, caret_major_match));
    try std.testing.expect(!try satisfies(caret_major, "1.0.0"));

    const tilde_minor = try std.fmt.bufPrint(&range_buf, "~1.{d}.0", .{max});
    try std.testing.expect(try satisfies(tilde_minor, tilde_minor[1..]));
    const tilde_minor_match = try std.fmt.bufPrint(&ver_buf, "1.{d}.42", .{max});
    try std.testing.expect(try satisfies(tilde_minor, tilde_minor_match));
    try std.testing.expect(!try satisfies(tilde_minor, "2.0.0"));

    const tilde_major_minor = try std.fmt.bufPrint(&range_buf, "~{d}.{d}.0", .{ max, max });
    try std.testing.expect(try satisfies(tilde_major_minor, tilde_major_minor[1..]));
    try std.testing.expect(!try satisfies(tilde_major_minor, "0.4.0"));

    const compound = try std.fmt.bufPrint(&range_buf, ">=0.4.0, ^0.0.{d}", .{max});
    try std.testing.expect(!try satisfies(compound, "0.4.0"));
    const compound_match = try std.fmt.bufPrint(&range_buf, "^{d}.0.0, >=0.4.0", .{max});
    const compound_target = try std.fmt.bufPrint(&ver_buf, "{d}.5.2", .{max});
    try std.testing.expect(try satisfies(compound_match, compound_target));
}
