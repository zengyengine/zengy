//! Package install manifest (`zengy.toml`) parsing and `build.zig` hook generation.
//!
//! Every package (official or community) may ship a `zengy.toml` that declares how `zengy add`
//! must provision it in the *user's* project, so no binaries ever need to live in the package repo:
//!
//! ```toml
//! name  = "sdl3"
//! entry = "include/SDL3/SDL.h"
//!
//! [[dependency]]            # fetched with `zig fetch --save` (hash verified by Zig)
//! name = "sdl3_win64"
//! url  = "https://github.com/libsdl-org/SDL/releases/download/release-3.4.20/SDL3-3.4.20-win32-x64.zip"
//! platforms = ["windows-x86_64"]
//!
//! [[install]]               # copied next to the executables (zig-out/bin)
//! dependency = "sdl3_win64"
//! path = "SDL3.dll"
//! platforms = ["windows-x86_64"]
//! ```
//!
//! Manifests from the community are untrusted input and end up as Zig code in the user's
//! `build.zig`, so every field is strictly validated before anything is generated.

const std = @import("std");
const builtin = @import("builtin");
const engine_range = @import("engine_range.zig");

/// Anchor line the generated hooks are inserted after (must live inside `build()` after `target`).
pub const ANCHOR = "// zengy:install-hooks";

pub const Dependency = struct {
    name: []const u8 = "",
    url: []const u8 = "",
    platforms: []const []const u8 = &.{},
};

pub const Install = struct {
    dependency: []const u8 = "",
    path: []const u8 = "",
    platforms: []const []const u8 = &.{},
};

/// Declarative integration metadata. No arbitrary Zig expressions or shell commands.
pub const Registration = enum { static_module, ui_frontend, native_plugin };

pub const Integration = struct {
    registration: ?Registration = null,
    module: []const u8 = "",
    entry: []const u8 = "",
    format: []const u8 = "",
};

/// A managed package graph edge. An absent source selects `zengyengine/<name>` on GitHub at `version`.
/// Explicit Git sources must identify a tag or commit; editable local sources
/// are resolved relative to the declaring local package, never a Git archive.
pub const PackageRequirement = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    source: []const u8 = "",
};

pub const Manifest = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    engine: []const u8 = "",
    entry: []const u8 = "",
    license_files: []const []const u8 = &.{},
    dependencies: []const Dependency = &.{},
    installs: []const Install = &.{},
    integration: ?Integration = null,
    requires: []const PackageRequirement = &.{},
};

pub const Error = error{
    InvalidLine,
    InvalidValue,
    UnknownKey,
    UnknownSection,
    InvalidName,
    InvalidUrl,
    InvalidPath,
    InvalidPlatform,
    UnknownDependency,
    DuplicateDependency,
    DuplicateInstallDestination,
    DuplicateLicenseFile,
    InstallPlatformUnavailable,
    InvalidIntegration,
    DuplicateIntegrationField,
    NoAnchor,
    UnterminatedBlock,
    OutOfMemory,
};

/// Platform string of the machine running the CLI, e.g. `windows-x86_64`.
pub const host_platform = @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.cpu.arch);

pub fn platformMatches(platforms: []const []const u8, platform: []const u8) bool {
    if (platforms.len == 0) return true;
    for (platforms) |p| {
        if (std.mem.eql(u8, p, platform)) return true;
    }
    return false;
}

const Section = enum { top, dependency, install, integration, requires };

pub fn parse(arena: std.mem.Allocator, src: []const u8) Error!Manifest {
    var m: Manifest = .{};
    var deps: std.ArrayList(Dependency) = .empty;
    var installs: std.ArrayList(Install) = .empty;
    var required: std.ArrayList(PackageRequirement) = .empty;
    var license_files_declared = false;
    var section: Section = .top;

    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '[') {
            if (std.mem.eql(u8, line, "[[dependency]]")) {
                try deps.append(arena, .{});
                section = .dependency;
            } else if (std.mem.eql(u8, line, "[[install]]")) {
                try installs.append(arena, .{});
                section = .install;
            } else if (std.mem.eql(u8, line, "[[requires]]")) {
                if (required.items.len >= 512) return error.InvalidValue;
                try required.append(arena, .{});
                section = .requires;
            } else if (std.mem.eql(u8, line, "[integration]")) {
                if (m.integration != null) return error.DuplicateIntegrationField;
                m.integration = .{};
                section = .integration;
            } else return error.UnknownSection;
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidLine;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");

        switch (section) {
            .top => {
                if (std.mem.eql(u8, key, "name")) {
                    m.name = try parseString(value);
                } else if (std.mem.eql(u8, key, "version")) {
                    if (m.version.len != 0) return error.InvalidValue;
                    m.version = try parseString(value);
                } else if (std.mem.eql(u8, key, "engine")) {
                    if (m.engine.len != 0) return error.InvalidValue;
                    m.engine = try parseString(value);
                } else if (std.mem.eql(u8, key, "entry")) {
                    m.entry = try parseString(value);
                } else if (std.mem.eql(u8, key, "license_files")) {
                    if (license_files_declared) return error.DuplicateLicenseFile;
                    license_files_declared = true;
                    m.license_files = try parseStringArray(arena, value);
                } else return error.UnknownKey;
            },
            .integration => {
                const integration = &m.integration.?;
                const parsed = try parseString(value);
                if (std.mem.eql(u8, key, "registration")) {
                    if (integration.registration != null) return error.DuplicateIntegrationField;
                    integration.registration = if (std.mem.eql(u8, parsed, "static"))
                        .static_module
                    else if (std.mem.eql(u8, parsed, "ui-frontend"))
                        .ui_frontend
                    else if (std.mem.eql(u8, parsed, "native"))
                        .native_plugin
                    else
                        return error.InvalidIntegration;
                } else if (std.mem.eql(u8, key, "module")) {
                    if (integration.module.len != 0) return error.DuplicateIntegrationField;
                    if (parsed.len == 0) return error.InvalidIntegration;
                    integration.module = parsed;
                } else if (std.mem.eql(u8, key, "entry")) {
                    if (integration.entry.len != 0) return error.DuplicateIntegrationField;
                    if (parsed.len == 0) return error.InvalidIntegration;
                    integration.entry = parsed;
                } else if (std.mem.eql(u8, key, "format")) {
                    if (integration.format.len != 0) return error.DuplicateIntegrationField;
                    if (parsed.len == 0) return error.InvalidIntegration;
                    integration.format = parsed;
                } else return error.UnknownKey;
            },
            .requires => {
                const requirement = &required.items[required.items.len - 1];
                const parsed = try parseString(value);
                if (parsed.len == 0) return error.InvalidValue;
                if (std.mem.eql(u8, key, "name")) {
                    if (requirement.name.len != 0) return error.InvalidValue;
                    requirement.name = parsed;
                } else if (std.mem.eql(u8, key, "version")) {
                    if (requirement.version.len != 0) return error.InvalidValue;
                    requirement.version = parsed;
                } else if (std.mem.eql(u8, key, "source")) {
                    if (requirement.source.len != 0) return error.InvalidValue;
                    requirement.source = parsed;
                } else return error.UnknownKey;
            },
            .dependency => {
                const d = &deps.items[deps.items.len - 1];
                if (std.mem.eql(u8, key, "name")) {
                    d.name = try parseString(value);
                } else if (std.mem.eql(u8, key, "url")) {
                    d.url = try parseString(value);
                } else if (std.mem.eql(u8, key, "platforms")) {
                    d.platforms = try parseStringArray(arena, value);
                } else return error.UnknownKey;
            },
            .install => {
                const i = &installs.items[installs.items.len - 1];
                if (std.mem.eql(u8, key, "dependency")) {
                    i.dependency = try parseString(value);
                } else if (std.mem.eql(u8, key, "path")) {
                    i.path = try parseString(value);
                } else if (std.mem.eql(u8, key, "platforms")) {
                    i.platforms = try parseStringArray(arena, value);
                } else return error.UnknownKey;
            },
        }
    }

    m.dependencies = deps.items;
    m.installs = installs.items;
    m.requires = required.items;
    try validate(m);
    return m;
}

fn stripComment(line: []const u8) []const u8 {
    var in_quote = false;
    for (line, 0..) |c, i| {
        if (c == '"') in_quote = !in_quote;
        if (c == '#' and !in_quote) return line[0..i];
    }
    return line;
}

fn parseString(value: []const u8) Error![]const u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return error.InvalidValue;
    const inner = value[1 .. value.len - 1];
    // No escapes or embedded quotes: keeps generated code trivially safe.
    if (std.mem.indexOfAny(u8, inner, "\"\\") != null) return error.InvalidValue;
    return inner;
}

fn parseStringArray(arena: std.mem.Allocator, value: []const u8) Error![]const []const u8 {
    if (value.len < 2 or value[0] != '[' or value[value.len - 1] != ']') return error.InvalidValue;
    const inner = std.mem.trim(u8, value[1 .. value.len - 1], " \t");
    var out: std.ArrayList([]const u8) = .empty;
    if (inner.len == 0) return out.items;
    var parts = std.mem.splitScalar(u8, inner, ',');
    while (parts.next()) |part| {
        try out.append(arena, try parseString(std.mem.trim(u8, part, " \t")));
    }
    return out.items;
}

fn isIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

fn isPackageName(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}

fn isSafePath(s: []const u8) bool {
    if (s.len == 0 or s[0] == '/') return false;
    for (s) |c| if (c < 0x20 or c == 0x7f or c == '"' or c == '\\' or c == ':') return false;
    var segs = std.mem.splitScalar(u8, s, '/');
    while (segs.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return false;
    }
    return true;
}

fn isPlatform(s: []const u8) bool {
    const dash = std.mem.indexOfScalar(u8, s, '-') orelse return false;
    return isIdent(s[0..dash]) and isIdent(s[dash + 1 ..]);
}

/// Only simple identifiers may be emitted into generated Zig source.
fn isIntegrationIdent(value: []const u8) bool {
    if (value.len == 0 or value.len > 80) return false;
    if (!(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) return false;
    return isIdent(value);
}

fn validateIntegration(integration: Integration) Error!void {
    const registration = integration.registration orelse return error.InvalidIntegration;
    switch (registration) {
        .static_module, .ui_frontend => {
            if (!isIntegrationIdent(integration.module) or !isIntegrationIdent(integration.entry)) return error.InvalidIntegration;
            if (registration == .ui_frontend) {
                if (!isPackageName(integration.format) or integration.format.len > 80) return error.InvalidIntegration;
            } else if (integration.format.len != 0) return error.InvalidIntegration;
        },
        .native_plugin => {
            if (integration.module.len != 0 or integration.entry.len != 0 or integration.format.len != 0) return error.InvalidIntegration;
        },
    }
}

fn validate(m: Manifest) Error!void {
    if (m.version.len != 0) _ = std.SemanticVersion.parse(m.version) catch return error.InvalidValue;
    if (m.engine.len != 0) engine_range.validate(m.engine) catch return error.InvalidValue;
    if (m.integration) |integration| {
        if (m.name.len == 0) return error.InvalidName;
        try validateIntegration(integration);
    }
    if (m.name.len != 0 and !isPackageName(m.name)) return error.InvalidName;
    if (m.entry.len != 0 and !isSafePath(m.entry)) return error.InvalidPath;
    for (m.license_files, 0..) |path, index| {
        if (!isSafePath(path)) return error.InvalidPath;
        for (m.license_files[0..index]) |previous| {
            if (std.mem.eql(u8, previous, path)) return error.DuplicateLicenseFile;
        }
    }

    if (m.requires.len != 0 and m.integration == null) return error.InvalidIntegration;
    for (m.requires, 0..) |requirement, index| {
        if (requirement.name.len == 0 or requirement.name.len > 80 or requirement.name[0] < 'a' or requirement.name[0] > 'z') return error.InvalidName;
        for (requirement.name) |c| if (!(c >= 'a' and c <= 'z') and !std.ascii.isDigit(c) and c != '-') return error.InvalidName;
        _ = std.SemanticVersion.parse(requirement.version) catch return error.InvalidValue;
        if (requirement.source.len > 4096 or std.fs.path.isAbsolute(requirement.source)) return error.InvalidValue;
        for (requirement.source) |c| if (c < 32 or c == 127) return error.InvalidValue;
        for (m.requires[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, requirement.name)) return error.InvalidValue;
        }
    }
    for (m.dependencies, 0..) |d, index| {
        if (!isIdent(d.name)) return error.InvalidName;
        if (!std.mem.startsWith(u8, d.url, "https://")) return error.InvalidUrl;
        for (d.url) |c| if (c <= 0x20 or c == 0x7f or c == '"' or c == '\\' or c == '\'') return error.InvalidUrl;
        for (d.platforms) |p| if (!isPlatform(p)) return error.InvalidPlatform;
        for (m.dependencies[0..index]) |previous| if (std.mem.eql(u8, previous.name, d.name)) return error.DuplicateDependency;
    }
    for (m.installs, 0..) |i, index| {
        if (!isSafePath(i.path)) return error.InvalidPath;
        for (i.platforms) |p| if (!isPlatform(p)) return error.InvalidPlatform;
        var known: ?Dependency = null;
        for (m.dependencies) |d| {
            if (std.mem.eql(u8, d.name, i.dependency)) known = d;
        }
        const dependency = known orelse return error.UnknownDependency;
        if (dependency.platforms.len != 0) {
            if (i.platforms.len == 0) return error.InstallPlatformUnavailable;
            for (i.platforms) |platform| {
                var available = false;
                for (dependency.platforms) |candidate| if (std.mem.eql(u8, candidate, platform)) {
                    available = true;
                };
                if (!available) return error.InstallPlatformUnavailable;
            }
        }
        for (m.installs[0..index]) |previous| {
            const left = basename(previous.path);
            const right = basename(i.path);
            if (!std.mem.eql(u8, left, right)) continue;
            if (previous.platforms.len == 0 or i.platforms.len == 0) return error.DuplicateInstallDestination;
            for (previous.platforms) |left_platform| for (i.platforms) |right_platform| {
                if (std.mem.eql(u8, left_platform, right_platform)) return error.DuplicateInstallDestination;
            };
        }
    }
}

fn basename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn beginMarker(arena: std.mem.Allocator, pkg: []const u8) Error![]u8 {
    return std.fmt.allocPrint(arena, "// zengy:begin {s}", .{pkg});
}

fn endMarker(arena: std.mem.Allocator, pkg: []const u8) Error![]u8 {
    return std.fmt.allocPrint(arena, "// zengy:end {s}", .{pkg});
}

/// Renders the marker-delimited hook block (no trailing newline). Requires `b` and `target`
/// in scope at the anchor; platform gating happens at build time so cross-compiling works.
pub fn renderBlock(arena: std.mem.Allocator, pkg: []const u8, m: Manifest) Error![]u8 {
    return renderBlockForStep(arena, pkg, m, "b.getInstallStep()");
}

/// Render managed-game runtime artifact hooks onto a caller-owned build step.
/// The managed `runtime` step does not run Zig's default `install` step.
pub fn renderBlockForStep(arena: std.mem.Allocator, pkg: []const u8, m: Manifest, step: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "    {s}\n", .{try beginMarker(arena, pkg)}));
    for (m.installs) |i| {
        var cond: std.ArrayList(u8) = .empty;
        for (i.platforms, 0..) |p, idx| {
            const dash = std.mem.indexOfScalar(u8, p, '-').?;
            if (idx != 0) try cond.appendSlice(arena, " or ");
            try cond.appendSlice(arena, try std.fmt.allocPrint(
                arena,
                "(target.result.os.tag == .{s} and target.result.cpu.arch == .{s})",
                .{ p[0..dash], p[dash + 1 ..] },
            ));
        }
        if (cond.items.len == 0) try cond.appendSlice(arena, "true");
        try out.appendSlice(arena, try std.fmt.allocPrint(
            arena,
            \\    if ({s}) {{
            \\        if (b.lazyDependency("{s}", .{{}})) |zengy_dep| {{
            \\            {s}.dependOn(&b.addInstallBinFile(zengy_dep.path("{s}"), "{s}").step);
            \\        }}
            \\    }}
            \\
        ,
            .{ cond.items, i.dependency, step, i.path, basename(i.path) },
        ));
    }
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, "    {s}", .{try endMarker(arena, pkg)}));
    return out.items;
}

/// Replaces the package's existing hook block, or inserts `block` right after `ANCHOR`.
/// Idempotent: applying the same block twice yields identical output.
pub fn applyBlock(arena: std.mem.Allocator, build_zig: []const u8, pkg: []const u8, block: []const u8) Error![]u8 {
    const begin = try beginMarker(arena, pkg);
    const end = try endMarker(arena, pkg);

    var out: std.ArrayList(u8) = .empty;
    var first = true;
    var in_block = false;
    var done = false;

    // An existing block is replaced in place; the anchor is only used for the first insertion.
    var has_block = false;
    var scan = std.mem.splitScalar(u8, build_zig, '\n');
    while (scan.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), begin)) has_block = true;
    }

    var lines = std.mem.splitScalar(u8, build_zig, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (in_block) {
            if (std.mem.eql(u8, t, end)) in_block = false;
            continue;
        }
        if (!done and std.mem.eql(u8, t, begin)) {
            if (!first) try out.append(arena, '\n');
            try out.appendSlice(arena, block);
            first = false;
            in_block = true;
            done = true;
            continue;
        }
        if (!first) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
        first = false;
        if (!has_block and !done and std.mem.eql(u8, t, ANCHOR)) {
            try out.append(arena, '\n');
            try out.appendSlice(arena, block);
            done = true;
        }
    }
    if (in_block) return error.UnterminatedBlock;
    if (!done) return error.NoAnchor;
    return out.items;
}

/// Removes one package-owned hook block without disturbing user code or other packages.
/// Missing blocks are treated as already removed; malformed or duplicate markers fail closed.
pub fn removeBlock(arena: std.mem.Allocator, build_zig: []const u8, pkg: []const u8) Error![]u8 {
    const begin = try beginMarker(arena, pkg);
    const end = try endMarker(arena, pkg);
    var out: std.ArrayList(u8) = .empty;
    var in_block = false;
    var removed = false;
    var lines = std.mem.splitScalar(u8, build_zig, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, begin)) {
            if (in_block or removed) return error.DuplicateIntegrationField;
            in_block = true;
            removed = true;
            continue;
        }
        if (std.mem.eql(u8, trimmed, end)) {
            if (!in_block) return error.InvalidIntegration;
            in_block = false;
            continue;
        }
        if (in_block) continue;
        if (out.items.len != 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
    }
    if (in_block) return error.UnterminatedBlock;
    if (!removed) return arena.dupe(u8, build_zig);
    // splitScalar omits the final empty segment, so retain the original newline convention.
    if (std.mem.endsWith(u8, build_zig, "\n")) try out.append(arena, '\n');
    return out.items;
}

test "parse sdl3-style manifest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const m = try parse(arena_state.allocator(),
        \\# comment
        \\name = "sdl3"
        \\
        \\[[dependency]]
        \\name = "sdl3_win64"
        \\url = "https://github.com/libsdl-org/SDL/releases/download/release-3.4.20/SDL3-3.4.20-win32-x64.zip" # trailing
        \\platforms = ["windows-x86_64"]
        \\
        \\[[install]]
        \\dependency = "sdl3_win64"
        \\path = "SDL3.dll"
        \\platforms = ["windows-x86_64"]
    );
    try std.testing.expectEqualStrings("sdl3", m.name);
    try std.testing.expectEqual(@as(usize, 1), m.dependencies.len);
    try std.testing.expectEqualStrings("sdl3_win64", m.dependencies[0].name);
    try std.testing.expect(platformMatches(m.dependencies[0].platforms, "windows-x86_64"));
    try std.testing.expect(!platformMatches(m.dependencies[0].platforms, "linux-x86_64"));
    try std.testing.expectEqualStrings("SDL3.dll", m.installs[0].path);
}

test "parse rejects unsafe manifests" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const dep = "[[dependency]]\nname = \"x\"\nurl = \"https://e.com/x.zip\"\n";
    try std.testing.expectError(error.InvalidUrl, parse(a, "[[dependency]]\nname = \"x\"\nurl = \"http://e.com/x.zip\"\n"));
    try std.testing.expectError(error.InvalidPath, parse(a, dep ++ "[[install]]\ndependency = \"x\"\npath = \"../evil.dll\"\n"));
    try std.testing.expectError(error.InvalidValue, parse(a, dep ++ "[[install]]\ndependency = \"x\"\npath = \"a\\\\b.dll\"\n"));
    try std.testing.expectError(error.InvalidPath, parse(a, dep ++ "[[install]]\ndependency = \"x\"\npath = \"/abs/x.dll\"\n"));
    try std.testing.expectError(error.UnknownDependency, parse(a, dep ++ "[[install]]\ndependency = \"y\"\npath = \"a.dll\"\n"));
    try std.testing.expectError(error.InvalidName, parse(a, "[[dependency]]\nname = \"a b\"\nurl = \"https://e.com/x\"\n"));
    try std.testing.expectError(error.InvalidPlatform, parse(a, "[[dependency]]\nname = \"x\"\nurl = \"https://e.com/x\"\nplatforms = [\"win\"]\n"));
    try std.testing.expectError(error.UnknownKey, parse(a, "evil = \"1\"\n"));
    try std.testing.expectError(error.UnknownSection, parse(a, "[run]\n"));
}

test "license file declarations require unique safe relative paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const manifest = try parse(a,
        \\name = "sample"
        \\license_files = ["LICENSE", "licenses/THIRD-PARTY.txt"]
    );
    try std.testing.expectEqual(@as(usize, 2), manifest.license_files.len);
    try std.testing.expectEqualStrings("LICENSE", manifest.license_files[0]);
    try std.testing.expectEqualStrings("licenses/THIRD-PARTY.txt", manifest.license_files[1]);

    try std.testing.expectError(error.InvalidPath, parse(a, "license_files = [\"../LICENSE\"]\n"));
    try std.testing.expectError(error.InvalidPath, parse(a, "license_files = [\"/LICENSE\"]\n"));
    try std.testing.expectError(error.InvalidPath, parse(a, "license_files = [\"C:/LICENSE\"]\n"));
    try std.testing.expectError(error.InvalidValue, parse(a, "license_files = [\"licenses\\\\LICENSE\"]\n"));
    try std.testing.expectError(error.InvalidPath, parse(a, "license_files = [\"licenses//LICENSE\"]\n"));
    try std.testing.expectError(error.DuplicateLicenseFile, parse(a, "license_files = [\"LICENSE\", \"LICENSE\"]\n"));
    try std.testing.expectError(error.DuplicateLicenseFile, parse(a, "license_files = []\nlicense_files = []\n"));
}

test "block render and idempotent apply" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m = try parse(a,
        \\[[dependency]]
        \\name = "sdl3_win64"
        \\url = "https://e.com/x.zip"
        \\[[install]]
        \\dependency = "sdl3_win64"
        \\path = "bin/SDL3.dll"
        \\platforms = ["windows-x86_64"]
    );
    const block = try renderBlock(a, "sdl3", m);
    try std.testing.expect(std.mem.indexOf(u8, block, "target.result.os.tag == .windows") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "zengy_dep.path(\"bin/SDL3.dll\"), \"SDL3.dll\"") != null);

    const src = "pub fn build(b: *std.Build) void {\n    const target = b.standardTargetOptions(.{});\n    // zengy:install-hooks\n}\n";
    const once = try applyBlock(a, src, "sdl3", block);
    try std.testing.expect(std.mem.indexOf(u8, once, "zengy:begin sdl3") != null);
    try std.testing.expect(std.mem.endsWith(u8, once, "\n}\n"));
    const twice = try applyBlock(a, once, "sdl3", block);
    try std.testing.expectEqualStrings(once, twice);

    const changed = try applyBlock(a, once, "sdl3", "    // zengy:begin sdl3\n    // zengy:end sdl3");
    try std.testing.expect(std.mem.indexOf(u8, changed, "lazyDependency") == null);

    const other = try applyBlock(a, once, "physics-jolt", "    // zengy:begin physics-jolt\n    // zengy:end physics-jolt");
    const without_sdl = try removeBlock(a, other, "sdl3");
    try std.testing.expect(std.mem.indexOf(u8, without_sdl, "zengy:begin sdl3") == null);
    try std.testing.expect(std.mem.indexOf(u8, without_sdl, "zengy:begin physics-jolt") != null);
    const twice_removed = try removeBlock(a, without_sdl, "sdl3");
    try std.testing.expectEqualStrings(without_sdl, twice_removed);
    try std.testing.expectError(error.UnterminatedBlock, removeBlock(a, "// zengy:begin sdl3\n", "sdl3"));

    try std.testing.expectError(error.NoAnchor, applyBlock(a, "pub fn build() void {}\n", "sdl3", block));
    try std.testing.expectError(error.UnterminatedBlock, applyBlock(a, "// zengy:begin sdl3\n", "sdl3", block));
}

test "parse declared static and UI integrations without package-specific logic" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m = try parse(a,
        \\name = "custom-weather"
        \\[integration]
        \\registration = "static"
        \\module = "weather"
        \\entry = "module"
    );
    try std.testing.expectEqual(Registration.static_module, m.integration.?.registration.?);
    try std.testing.expectEqualStrings("weather", m.integration.?.module);
    const ui = try parse(a,
        \\name = "custom-ui"
        \\[integration]
        \\registration = "ui-frontend"
        \\module = "custom_ui"
        \\entry = "parseIntoTree"
        \\format = "custom"
    );
    try std.testing.expectEqual(Registration.ui_frontend, ui.integration.?.registration.?);
    try std.testing.expectEqualStrings("custom", ui.integration.?.format);
    const native = try parse(a, "name = \"native-extension\"\n[integration]\nregistration = \"native\"\n");
    try std.testing.expectEqual(Registration.native_plugin, native.integration.?.registration.?);
}

test "integration metadata rejects missing fields and unsafe code generation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = "name = \"extension\"\n[integration]\n";
    try std.testing.expectError(error.InvalidIntegration, parse(a, base ++ "registration = \"static\"\nmodule = \"test_module\"\n"));
    try std.testing.expectError(error.InvalidIntegration, parse(a, base ++ "registration = \"static\"\nmodule = \"test_module\"\nentry = \"module();\"\n"));
    try std.testing.expectError(error.InvalidIntegration, parse(a, base ++ "registration = \"ui-frontend\"\nmodule = \"test_module\"\nentry = \"parse\"\n"));
    try std.testing.expectError(error.InvalidIntegration, parse(a, base ++ "registration = \"native\"\nentry = \"module\"\n"));
    try std.testing.expectError(error.DuplicateIntegrationField, parse(a, base ++ "registration = \"native\"\n[integration]\n"));
    try std.testing.expectError(error.DuplicateIntegrationField, parse(a, base ++ "registration = \"native\"\nregistration = \"static\"\n"));
    try std.testing.expectError(error.InvalidIntegration, parse(a, base ++ "registration = \"script\"\n"));
}

test "managed package requirements use explicit exact versions and sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "name = \"weather\"\n[integration]\nregistration = \"native\"\n";
    const parsed = try parse(a, base ++ "[[requires]]\nname = \"character\"\nversion = \"0.1.0\"\n[[requires]]\nname = \"wind\"\nversion = \"1.2.3\"\nsource = \"../wind\"\n");
    try std.testing.expectEqual(@as(usize, 2), parsed.requires.len);
    try std.testing.expectEqualStrings("", parsed.requires[0].source);
    try std.testing.expectEqualStrings("../wind", parsed.requires[1].source);
    try std.testing.expectError(error.InvalidValue, parse(a, base ++ "[[requires]]\nname = \"wind\"\nversion = \"^1.2.3\"\n"));
    try std.testing.expectError(error.InvalidValue, parse(a, base ++ "[[requires]]\nname = \"wind\"\nversion = \"1.2.3\"\n[[requires]]\nname = \"wind\"\nversion = \"1.2.3\"\n"));
}

test "external dependency names and runtime destinations cannot collide" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base = "name = \"sample\"\nversion = \"0.1.0\"\nengine = \"0.3.0\"\n[integration]\nregistration = \"static\"\nmodule = \"sample\"\nentry = \"module\"\n";
    try std.testing.expectError(error.DuplicateDependency, parse(a, base ++
        \\[[dependency]]
        \\name = "runtime"
        \\url = "https://example.com/a.zip"
        \\[[dependency]]
        \\name = "runtime"
        \\url = "https://example.com/b.zip"
    ));
    try std.testing.expectError(error.DuplicateInstallDestination, parse(a, base ++
        \\[[dependency]]
        \\name = "runtime"
        \\url = "https://example.com/a.zip"
        \\[[install]]
        \\dependency = "runtime"
        \\path = "x64/runtime.dll"
        \\platforms = ["windows-x86_64"]
        \\[[install]]
        \\dependency = "runtime"
        \\path = "arm64/runtime.dll"
        \\platforms = ["windows-x86_64"]
    ));
}

test "runtime install platform filters must be covered by their artifact dependency" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectError(error.InstallPlatformUnavailable, parse(a,
        \\name = "sample"
        \\version = "0.1.0"
        \\engine = "0.3.0"
        \\[integration]
        \\registration = "native"
        \\[[dependency]]
        \\name = "win_sdk"
        \\url = "https://example.com/runtime.zip"
        \\platforms = ["windows-x86_64"]
        \\[[install]]
        \\dependency = "win_sdk"
        \\path = "bin/runtime.dll"
    ));
}

test "engine accepts version ranges and rejects malformed ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const template = "name = \"sample\"\nversion = \"0.1.0\"\nengine = \"{s}\"\n[integration]\nregistration = \"native\"\n";
    for ([_][]const u8{ "0.4.0", "^0.4.0", "~1.4.0", ">=1.2.0, <2.0.0", "=0.4.0" }) |range| {
        const m = try parse(a, try std.fmt.allocPrint(a, template, .{range}));
        try std.testing.expectEqualStrings(range, m.engine);
    }
    for ([_][]const u8{ "0.4.x", "^0.4", ">=", "0.4.0 || 0.5.0" }) |range| {
        try std.testing.expectError(error.InvalidValue, parse(a, try std.fmt.allocPrint(a, template, .{range})));
    }
    const max_patch_range = try std.fmt.allocPrint(a, "^0.0.{d}", .{std.math.maxInt(usize)});
    const parsed_max = try parse(a, try std.fmt.allocPrint(a, template, .{max_patch_range}));
    try std.testing.expectEqualStrings(max_patch_range, parsed_max.engine);
}
