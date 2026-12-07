//! Descriptive `zengy.plugin.toml` parsing and validation.

const std = @import("std");

/// Plugin metadata consumed by the CLI; build dependencies remain in build.zig.zon.
pub const Manifest = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    version: []const u8 = "",
    description: []const u8 = "",
    license: []const u8 = "",
    engine: []const u8 = "",
    runtime_entry: []const u8 = "",
    editor_entry: []const u8 = "",
    headless: bool = false,
    rendering: bool = false,
    components: []const []const u8 = &.{},
    systems: []const []const u8 = &.{},
    resources: []const []const u8 = &.{}
};

/// Parse/validation failures with stable names suitable for CLI diagnostics.
pub const Error = error{
    InvalidLine,
    InvalidValue,
    UnknownSection,
    UnknownKey,
    MissingRequiredField,
    InvalidPluginId,
    InvalidVersion,
    InvalidCompatibility,
    InvalidEntryPath,
    OutOfMemory,
};

const Section = enum { none, plugin, compatibility, entrypoints, features, provides };

/// Parses the supported strict subset of TOML used by plugin metadata.
pub fn parse(allocator: std.mem.Allocator, source: []const u8) Error!Manifest {
    var manifest: Manifest = .{};
    var components: std.ArrayList([]const u8) = .empty;
    var systems: std.ArrayList([]const u8) = .empty;
    var resources: std.ArrayList([]const u8) = .empty;
    var section: Section = .none;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            section = if (std.mem.eql(u8, line, "[plugin]")) .plugin else if (std.mem.eql(u8, line, "[compatibility]")) .compatibility else if (std.mem.eql(u8, line, "[entrypoints]")) .entrypoints else if (std.mem.eql(u8, line, "[features]")) .features else if (std.mem.eql(u8, line, "[provides]")) .provides else return error.UnknownSection;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidLine;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        switch (section) {
            .none => return error.UnknownSection,
            .plugin => {
                if (std.mem.eql(u8, key, "id")) manifest.id = try parseString(value)
                else if (std.mem.eql(u8, key, "name")) manifest.name = try parseString(value)
                else if (std.mem.eql(u8, key, "version")) manifest.version = try parseString(value)
                else if (std.mem.eql(u8, key, "description")) manifest.description = try parseString(value)
                else if (std.mem.eql(u8, key, "license")) manifest.license = try parseString(value)
                else return error.UnknownKey;
            },
            .compatibility => {
                if (!std.mem.eql(u8, key, "engine")) return error.UnknownKey;
                manifest.engine = try parseString(value);
            },
            .entrypoints => {
                if (std.mem.eql(u8, key, "runtime")) manifest.runtime_entry = try parseString(value)
                else if (std.mem.eql(u8, key, "editor")) manifest.editor_entry = try parseString(value)
                else return error.UnknownKey;
            },
            .features => {
                const flag = try parseBool(value);
                if (std.mem.eql(u8, key, "headless")) manifest.headless = flag
                else if (std.mem.eql(u8, key, "rendering")) manifest.rendering = flag
                else return error.UnknownKey;
            },
            .provides => {
                const values = try parseArray(allocator, value);
                if (std.mem.eql(u8, key, "components")) components = try appendValues(allocator, components, values)
                else if (std.mem.eql(u8, key, "systems")) systems = try appendValues(allocator, systems, values)
                else if (std.mem.eql(u8, key, "resources")) resources = try appendValues(allocator, resources, values)
                else return error.UnknownKey;
            },
        }
    }
    manifest.components = components.items;
    manifest.systems = systems.items;
    manifest.resources = resources.items;
    try validate(manifest);
    return manifest;
}

fn appendValues(a: std.mem.Allocator, old: std.ArrayList([]const u8), added: []const []const u8) Error!std.ArrayList([]const u8) {
    var out = old;
    try out.appendSlice(a, added);
    return out;
}

fn stripComment(line: []const u8) []const u8 {
    var quoted = false;
    for (line, 0..) |c, i| {
        if (c == '"') quoted = !quoted;
        if (c == '#' and !quoted) return line[0..i];
    }
    return line;
}

fn parseString(value: []const u8) Error![]const u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return error.InvalidValue;
    const inner = value[1 .. value.len - 1];
    if (std.mem.indexOfAny(u8, inner, "\"\\") != null) return error.InvalidValue;
    return inner;
}

fn parseBool(value: []const u8) Error!bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return error.InvalidValue;
}

fn parseArray(allocator: std.mem.Allocator, value: []const u8) Error![]const []const u8 {
    if (value.len < 2 or value[0] != '[' or value[value.len - 1] != ']') return error.InvalidValue;
    const inside = std.mem.trim(u8, value[1 .. value.len - 1], " \t");
    var out: std.ArrayList([]const u8) = .empty;
    if (inside.len == 0) return out.items;
    var parts = std.mem.splitScalar(u8, inside, ',');
    while (parts.next()) |part| try out.append(allocator, try parseString(std.mem.trim(u8, part, " \t")));
    return out.items;
}

fn validDottedId(id: []const u8) bool {
    if (id.len == 0) return false;
    var parts = std.mem.splitScalar(u8, id, '.');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// Returns whether an ID is a dotted sequence of ASCII letters, digits, `_`, or `-`.
pub fn isValidPluginId(id: []const u8) bool {
    return validDottedId(id);
}

fn validVersion(version: []const u8, wildcard: bool) bool {
    var parts = std.mem.splitScalar(u8, version, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (wildcard and std.mem.eql(u8, part, "x") and count == 2) continue;
        if (part.len == 0) return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return count == 3;
}

fn safeRelativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.indexOfScalar(u8, path, '\\') != null or std.mem.indexOfScalar(u8, path, ':') != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn validate(m: Manifest) Error!void {
    if (m.id.len == 0 or m.name.len == 0 or m.version.len == 0 or m.engine.len == 0 or m.runtime_entry.len == 0) return error.MissingRequiredField;
    if (!validDottedId(m.id)) return error.InvalidPluginId;
    if (!validVersion(m.version, false)) return error.InvalidVersion;
    if (!validVersion(m.engine, true)) return error.InvalidCompatibility;
    if (!safeRelativePath(m.runtime_entry) or (m.editor_entry.len > 0 and !safeRelativePath(m.editor_entry))) return error.InvalidEntryPath;
}

test "plugin manifest parses metadata and capabilities" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try parse(arena_state.allocator(),
        "[plugin]\nid=\"community.inventory\"\nname=\"Inventory\"\nversion=\"0.1.0\"\n" ++
        "[compatibility]\nengine=\"0.3.x\"\n[entrypoints]\nruntime=\"src/plugin.zig\"\n" ++
        "[features]\nheadless=true\n[provides]\ncomponents=[\"Inventory\", \"ItemStack\"]\n",
    );
    try std.testing.expectEqualStrings("community.inventory", parsed.id);
    try std.testing.expect(parsed.headless);
    try std.testing.expectEqual(@as(usize, 2), parsed.components.len);
}

test "plugin manifest rejects missing fields, malformed versions, and traversal paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();
    try std.testing.expectError(error.MissingRequiredField, parse(allocator, "[plugin]\nid=\"a.b\"\n"));
    try std.testing.expectError(error.InvalidVersion, parse(allocator, "[plugin]\nid=\"a.b\"\nname=\"A\"\nversion=\"1.x.0\"\n[compatibility]\nengine=\"0.3.x\"\n[entrypoints]\nruntime=\"src/plugin.zig\"\n"));
    try std.testing.expectError(error.InvalidEntryPath, parse(allocator, "[plugin]\nid=\"a.b\"\nname=\"A\"\nversion=\"1.0.0\"\n[compatibility]\nengine=\"0.3.x\"\n[entrypoints]\nruntime=\"../plugin.zig\"\n"));
}
