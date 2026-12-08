//! Local plugin scaffolding and manifest discovery for the `zengy plugin` CLI.

const std = @import("std");
const manifest = @import("plugin_manifest.zig");
const cli_process = @import("process.zig");

const manifest_name = "zengy.plugin.toml";
const build_manifest_name = "build.zig.zon";

/// Runs the plugin project's own build or test step after validating its metadata.
pub fn buildOrTest(allocator: std.mem.Allocator, io: std.Io, action: BuildAction, root: []const u8) !void {
    try validatePluginDirectory(allocator, io, root);
    if (!cli_process.fileExists(allocator, io, root, "build.zig")) return error.PluginBuildFileNotFound;
    const zon_path = try std.fs.path.join(allocator, &.{ root, build_manifest_name });
    defer allocator.free(zon_path);
    const zon = try std.Io.Dir.cwd().readFileAlloc(io, zon_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(zon);
    try validateZon(allocator, zon);
    if (!(try hasDependency(allocator, zon, "zengy"))) {
        std.debug.print("This plugin project has no `zengy` Zig dependency. Run `zengy plugin add-engine <checkout-or-git-url> {s}` first.\n", .{root});
        return error.MissingEngineDependency;
    }
    const build_argv = [_][]const u8{ "zig", "build" };
    const test_argv = [_][]const u8{ "zig", "build", "test" };
    const argv: []const []const u8 = if (action == .build) &build_argv else &test_argv;
    try cli_process.runArgvIn(allocator, io, argv, root);
}

pub const BuildAction = enum { build, test_suite };

/// Adds a plugin package using Zig's local path or fetched Git dependency syntax.
/// The operation changes only `build.zig.zon`; it prints the source import wiring for review.
pub fn installDependency(allocator: std.mem.Allocator, io: std.Io, name: []const u8, source: []const u8, project_root: []const u8) !void {
    try installZigDependency(allocator, io, name, source, project_root, true);
}

/// Adds the Zengy engine dependency to a plugin project so its starter can build/test.
pub fn installEngineDependency(allocator: std.mem.Allocator, io: std.Io, source: []const u8, project_root: []const u8) !void {
    try installZigDependency(allocator, io, "zengy", source, project_root, false);
}

fn installZigDependency(allocator: std.mem.Allocator, io: std.Io, name: []const u8, source: []const u8, project_root: []const u8, require_plugin_manifest: bool) !void {
    if (!isZigIdentifier(name)) return error.InvalidDependencyName;
    const zon_path = try std.fs.path.join(allocator, &.{ project_root, build_manifest_name });
    defer allocator.free(zon_path);
    const before = try std.Io.Dir.cwd().readFileAlloc(io, zon_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(before);
    try validateZon(allocator, before);
    if (try hasDependency(allocator, before, name)) return error.PluginDependencyAlreadyExists;

    var normalized_source = source;
    var owned_source: ?[]u8 = null;
    defer if (owned_source) |path| allocator.free(path.ptr[0 .. path.len + 1]);
    if (std.mem.startsWith(u8, source, "git+https://")) {
        normalized_source = source;
    } else if (std.mem.startsWith(u8, source, "https://")) {
        return error.PluginSourceMustUseGitUrl;
    } else {
        const absolute_path = try std.Io.Dir.cwd().realPathFileAlloc(io, source, allocator);
        owned_source = absolute_path;
        if (require_plugin_manifest) {
            try validatePluginDirectory(allocator, io, absolute_path);
        } else {
            const engine_build_path = try std.fs.path.join(allocator, &.{ absolute_path, "build.zig" });
            defer allocator.free(engine_build_path);
            const engine_root_path = try std.fs.path.join(allocator, &.{ absolute_path, "src", "engine.zig" });
            defer allocator.free(engine_root_path);
            try std.Io.Dir.cwd().access(io, engine_build_path, .{});
            try std.Io.Dir.cwd().access(io, engine_root_path, .{});
        }
        const project_absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, project_root, allocator);
        defer allocator.free(project_absolute.ptr[0 .. project_absolute.len + 1]);
        if (std.mem.eql(u8, absolute_path, project_absolute)) return error.CannotInstallProjectIntoItself;
        const relative_path = try std.fs.path.relativeAlloc(allocator, project_absolute, null, project_absolute, absolute_path);
        defer allocator.free(relative_path);
        if (std.fs.path.isAbsolute(relative_path)) {
            std.debug.print("Local SDK or plugin and consumer must share a filesystem volume for a Zig relative dependency. Move one checkout or use an immutable archive.\n", .{});
            return error.LocalSdkDifferentVolume;
        }
        const updated = try addPathDependencyField(allocator, before, name, relative_path);
        defer allocator.free(updated);
        try validateZon(allocator, updated);
        try writeZonAtomically(io, zon_path, updated);
        std.debug.print("Added local Zig dependency '{s}' to {s} with a relative .path. Add its module to build.zig explicitly; no source was edited.\n", .{ name, zon_path });
        return;
    }

    const save_flag = try std.fmt.allocPrint(allocator, "--save-exact={s}", .{name});
    defer allocator.free(save_flag);
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ "zig", "fetch", save_flag, normalized_source },
        .cwd = .{ .path = project_root },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.stdout.len > 0) std.debug.print("{s}", .{result.stdout});
    if (result.stderr.len > 0) std.debug.print("{s}", .{result.stderr});
    const succeeded = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!succeeded) {
        const after_failure = std.Io.Dir.cwd().readFileAlloc(io, zon_path, allocator, .limited(2 * 1024 * 1024)) catch return error.PluginFetchFailed;
        defer allocator.free(after_failure);
        if (!std.mem.eql(u8, before, after_failure)) try writeZonAtomically(io, zon_path, before);
        return error.PluginFetchFailed;
    }

    const after = std.Io.Dir.cwd().readFileAlloc(io, zon_path, allocator, .limited(2 * 1024 * 1024)) catch {
        try writeZonAtomically(io, zon_path, before);
        return error.PluginDependencySaveFailed;
    };
    defer allocator.free(after);
    validateZon(allocator, after) catch {
        try writeZonAtomically(io, zon_path, before);
        return error.PluginDependencySaveFailed;
    };
    const was_saved = hasDependency(allocator, after, name) catch {
        try writeZonAtomically(io, zon_path, before);
        return error.PluginDependencySaveFailed;
    };
    if (!was_saved) {
        try writeZonAtomically(io, zon_path, before);
        return error.PluginDependencySaveFailed;
    }
    std.debug.print("Added Zig dependency '{s}' to {s}. Add its module to build.zig explicitly; no source was edited.\n", .{ name, zon_path });
}

/// Removes one named dependency from `build.zig.zon`, leaving `build.zig` source imports untouched.
/// The caller must remove any source references to the package separately.
pub fn removeDependency(allocator: std.mem.Allocator, io: std.Io, name: []const u8, project_root: []const u8) !void {
    if (!isZigIdentifier(name)) return error.InvalidDependencyName;
    const zon_path = try std.fs.path.join(allocator, &.{ project_root, build_manifest_name });
    defer allocator.free(zon_path);
    const source = try std.Io.Dir.cwd().readFileAlloc(io, zon_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(source);
    const updated = try removeDependencyField(allocator, source, name);
    defer allocator.free(updated);
    try validateZon(allocator, updated);
    try writeZonAtomically(io, zon_path, updated);
    std.debug.print("Removed dependency '{s}' from {s}. Remove any matching module wiring from build.zig separately.\n", .{ name, zon_path });
}

/// Development-only override. Restore the original package manifest even if the build fails.
pub fn buildWithLocalSdk(allocator: std.mem.Allocator, io: std.Io, root: []const u8, sdk_path: []const u8) !void {
    const zon_path = try std.fs.path.join(allocator, &.{ root, build_manifest_name });
    defer allocator.free(zon_path);
    const original = try std.Io.Dir.cwd().readFileAlloc(io, zon_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(original);
    const sdk_absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, sdk_path, allocator);
    defer allocator.free(sdk_absolute.ptr[0 .. sdk_absolute.len + 1]);
    const root_absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, root, allocator);
    defer allocator.free(root_absolute.ptr[0 .. root_absolute.len + 1]);
    const sdk_build = try std.fs.path.join(allocator, &.{ sdk_absolute, "build.zig" });
    defer allocator.free(sdk_build);
    try std.Io.Dir.cwd().access(io, sdk_build, .{});
    if (std.mem.eql(u8, sdk_absolute, root_absolute)) return error.CannotInstallProjectIntoItself;
    const relative = try std.fs.path.relativeAlloc(allocator, root_absolute, null, root_absolute, sdk_absolute);
    defer allocator.free(relative);
    if (std.fs.path.isAbsolute(relative)) return error.LocalSdkDifferentVolume;
    const removed = try removeDependencyField(allocator, original, "zengy");
    defer allocator.free(removed);
    const updated = try addPathDependencyField(allocator, removed, "zengy", relative);
    defer allocator.free(updated);
    try validateZon(allocator, updated);
    try writeZonAtomically(io, zon_path, updated);
    const result = cli_process.runArgvIn(allocator, io, &.{ "zig", "build", "-Doptimize=ReleaseSafe" }, root);
    // A failed restoration is reported rather than leaving a silently changed source pin.
    try writeZonAtomically(io, zon_path, original);
    try result;
}

fn validatePluginDirectory(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    const metadata_path = try std.fs.path.join(allocator, &.{ root, manifest_name });
    defer allocator.free(metadata_path);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, metadata_path, arena, .limited(512 * 1024));
    const parsed = try manifest.parse(arena, bytes);
    const entry = try std.fs.path.join(arena, &.{ root, parsed.runtime_entry });
    _ = try std.Io.Dir.cwd().readFileAlloc(io, entry, arena, .limited(1024 * 1024));
}

fn isZigIdentifier(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

pub fn validateZon(allocator: std.mem.Allocator, source: []const u8) !void {
    const terminated = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(terminated);
    var tree = try std.zig.Ast.parse(allocator, terminated, .{ .mode = .zon });
    defer tree.deinit(allocator);
    if (tree.errors.len != 0) return error.InvalidBuildManifest;
}

pub fn writeZonAtomically(io: std.Io, path: []const u8, source: []const u8) !void {
    var atomic_file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic_file.deinit(io);
    try atomic_file.file.writeStreamingAll(io, source);
    try atomic_file.replace(io);
}

pub fn hasDependency(allocator: std.mem.Allocator, source: []const u8, name: []const u8) !bool {
    return (try dependencyFieldSpan(allocator, source, name)) != null;
}

/// Return the existing direct dependency declaration without changing the manifest.
pub fn dependencyDeclaration(allocator: std.mem.Allocator, source: []const u8, name: []const u8) ![]const u8 {
    try validateZon(allocator, source);
    const span = (try dependencyFieldSpan(allocator, source, name)) orelse return error.PluginDependencyNotFound;
    return source[span.start..span.end];
}

/// Read the root SDK version using Zig tokens rather than matching nested dependency text.
pub fn rootVersion(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    try validateZon(allocator, source);
    const terminated = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(terminated);
    var tokenizer = std.zig.Tokenizer.init(terminated);
    var depth: i32 = 0;
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) return error.MissingRootVersion;
        if (token.tag == .l_brace) depth += 1;
        if (token.tag == .r_brace) depth -= 1;
        if (depth != 1 or token.tag != .period) continue;
        const name_token = tokenizer.next();
        if (name_token.tag != .identifier or !std.mem.eql(u8, tokenText(source, name_token), "version")) {
            if (name_token.tag == .l_brace) depth += 1;
            if (name_token.tag == .r_brace) depth -= 1;
            continue;
        }
        if (tokenizer.next().tag != .equal) return error.InvalidRootVersion;
        const value = tokenizer.next();
        if (value.tag != .string_literal) return error.InvalidRootVersion;
        const literal = tokenText(source, value);
        if (literal.len < 2) return error.InvalidRootVersion;
        return allocator.dupe(u8, literal[1 .. literal.len - 1]);
    }
}

pub fn rootVersionMatches(allocator: std.mem.Allocator, source: []const u8, version: []const u8) !bool {
    const actual = try rootVersion(allocator, source);
    defer allocator.free(actual);
    return std.mem.eql(u8, actual, version);
}

pub fn removeDependencyField(allocator: std.mem.Allocator, source: []const u8, name: []const u8) ![]u8 {
    try validateZon(allocator, source);
    const span = (try dependencyFieldSpan(allocator, source, name)) orelse return error.PluginDependencyNotFound;
    const out = try allocator.alloc(u8, source.len - (span.end - span.start));
    @memcpy(out[0..span.start], source[0..span.start]);
    @memcpy(out[span.start..], source[span.end..]);
    return out;
}

pub fn addPathDependencyField(allocator: std.mem.Allocator, source: []const u8, name: []const u8, path: []const u8) ![]u8 {
    if (!isZigIdentifier(name)) return error.InvalidDependencyName;
    if (std.fs.path.isAbsolute(path)) return error.LocalSdkDifferentVolume;
    try validateZon(allocator, source);
    if (try hasDependency(allocator, source, name)) return error.PluginDependencyAlreadyExists;
    const insertion = (try dependenciesOpenBraceEnd(allocator, source)) orelse return error.InvalidBuildManifest;

    var field: std.ArrayList(u8) = .empty;
    defer field.deinit(allocator);
    try field.appendSlice(allocator, "\n        .");
    try field.appendSlice(allocator, name);
    try field.appendSlice(allocator, " = .{ .path = \"");
    for (path) |byte| {
        switch (byte) {
            '\\' => try field.append(allocator, '/'),
            '"' => try field.appendSlice(allocator, "\\\""),
            '\n' => try field.appendSlice(allocator, "\\n"),
            '\r' => try field.appendSlice(allocator, "\\r"),
            '\t' => try field.appendSlice(allocator, "\\t"),
            else => try field.append(allocator, byte),
        }
    }
    try field.appendSlice(allocator, "\" },");

    const output = try allocator.alloc(u8, source.len + field.items.len);
    @memcpy(output[0..insertion], source[0..insertion]);
    @memcpy(output[insertion .. insertion + field.items.len], field.items);
    @memcpy(output[insertion + field.items.len ..], source[insertion..]);
    return output;
}

fn dependenciesOpenBraceEnd(allocator: std.mem.Allocator, source: []const u8) !?usize {
    const terminated = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(terminated);
    var tokenizer = std.zig.Tokenizer.init(terminated);
    var tokens: std.ArrayList(std.zig.Token) = .empty;
    defer tokens.deinit(allocator);
    while (true) {
        const token = tokenizer.next();
        try tokens.append(allocator, token);
        if (token.tag == .eof) break;
    }

    var root_depth: i32 = 0;
    var i: usize = 0;
    while (i + 4 < tokens.items.len) : (i += 1) {
        const token = tokens.items[i];
        if (token.tag == .l_brace) root_depth += 1;
        if (root_depth == 1 and token.tag == .period and
            tokens.items[i + 1].tag == .identifier and std.mem.eql(u8, tokenText(source, tokens.items[i + 1]), "dependencies") and
            tokens.items[i + 2].tag == .equal and tokens.items[i + 3].tag == .period and tokens.items[i + 4].tag == .l_brace)
        {
            return tokens.items[i + 4].loc.end;
        }
        if (token.tag == .r_brace) root_depth -= 1;
    }
    return null;
}

const SourceSpan = struct { start: usize, end: usize };

/// Locates a direct field under `.dependencies = .{ ... }` using Zig tokens, not text heuristics.
fn dependencyFieldSpan(allocator: std.mem.Allocator, source: []const u8, wanted_name: []const u8) !?SourceSpan {
    const terminated = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(terminated);
    var tokenizer = std.zig.Tokenizer.init(terminated);
    var tokens: std.ArrayList(std.zig.Token) = .empty;
    defer tokens.deinit(allocator);
    while (true) {
        const token = tokenizer.next();
        try tokens.append(allocator, token);
        if (token.tag == .eof) break;
    }

    var root_depth: i32 = 0;
    var dep_open: ?usize = null;
    var i: usize = 0;
    while (i + 4 < tokens.items.len) : (i += 1) {
        const token = tokens.items[i];
        if (token.tag == .l_brace) root_depth += 1;
        if (root_depth == 1 and token.tag == .period and
            tokens.items[i + 1].tag == .identifier and std.mem.eql(u8, tokenText(source, tokens.items[i + 1]), "dependencies") and
            tokens.items[i + 2].tag == .equal and tokens.items[i + 3].tag == .period and tokens.items[i + 4].tag == .l_brace)
        {
            dep_open = i + 4;
            break;
        }
        if (token.tag == .r_brace) root_depth -= 1;
    }
    const open = dep_open orelse return null;

    var curly: i32 = 1;
    var square: i32 = 0;
    var paren: i32 = 0;
    i = open + 1;
    while (i < tokens.items.len) : (i += 1) {
        const token = tokens.items[i];
        if (curly == 1 and square == 0 and paren == 0 and token.tag == .period and
            i + 2 < tokens.items.len and tokens.items[i + 1].tag == .identifier and
            std.mem.eql(u8, tokenText(source, tokens.items[i + 1]), wanted_name) and tokens.items[i + 2].tag == .equal)
        {
            var j = i + 3;
            curly = 1;
            square = 0;
            paren = 0;
            while (j < tokens.items.len) : (j += 1) {
                const value_token = tokens.items[j];
                if (value_token.tag == .comma and curly == 1 and square == 0 and paren == 0) {
                    return .{ .start = token.loc.start, .end = value_token.loc.end };
                }
                if (value_token.tag == .r_brace and curly == 1 and square == 0 and paren == 0) {
                    return .{ .start = token.loc.start, .end = value_token.loc.start };
                }
                switch (value_token.tag) {
                    .l_brace => curly += 1,
                    .r_brace => curly -= 1,
                    .l_bracket => square += 1,
                    .r_bracket => square -= 1,
                    .l_paren => paren += 1,
                    .r_paren => paren -= 1,
                    else => {},
                }
            }
            return null;
        }
        switch (token.tag) {
            .l_brace => curly += 1,
            .r_brace => {
                curly -= 1;
                if (curly == 0) return null;
            },
            .l_bracket => square += 1,
            .r_bracket => square -= 1,
            .l_paren => paren += 1,
            .r_paren => paren -= 1,
            else => {},
        }
    }
    return null;
}

fn tokenText(source: []const u8, token: std.zig.Token) []const u8 {
    return source[token.loc.start..token.loc.end];
}

const LocalPlugin = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    path: []const u8,
    invalid: ?[]const u8 = null,
};

/// Creates a minimal metadata manifest and Zig plugin type in a new directory.
/// Existing destination directories are rejected, so scaffolding never overwrites project files.
pub fn scaffold(allocator: std.mem.Allocator, io: std.Io, id: []const u8, destination: []const u8) !void {
    if (!manifest.isValidPluginId(id)) return error.InvalidPluginId;
    const parent = std.fs.path.dirname(destination) orelse ".";
    try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().createDir(io, destination, .default_dir);

    const src_dir = try std.fs.path.join(allocator, &.{ destination, "src" });
    defer allocator.free(src_dir);
    try std.Io.Dir.cwd().createDir(io, src_dir, .default_dir);

    const metadata_path = try std.fs.path.join(allocator, &.{ destination, manifest_name });
    defer allocator.free(metadata_path);
    const source_path = try std.fs.path.join(allocator, &.{ src_dir, "plugin.zig" });
    defer allocator.free(source_path);
    const build_path = try std.fs.path.join(allocator, &.{ destination, "build.zig" });
    defer allocator.free(build_path);
    const build_manifest_path = try std.fs.path.join(allocator, &.{ destination, build_manifest_name });
    defer allocator.free(build_manifest_path);

    const metadata = try renderManifest(allocator, id);
    defer allocator.free(metadata);
    const source = try renderSource(allocator, id);
    defer allocator.free(source);
    const build_source = try renderBuildZig(allocator);
    defer allocator.free(build_source);
    const build_manifest_source = try renderBuildZon(allocator, id);
    defer allocator.free(build_manifest_source);
    try writeNewFile(io, metadata_path, metadata);
    try writeNewFile(io, source_path, source);
    try writeNewFile(io, build_path, build_source);
    try writeNewFile(io, build_manifest_path, build_manifest_source);
    std.debug.print("Created plugin scaffold '{s}' ({s}). Run `zengy plugin add-engine <checkout-or-git-url> {s}` before building.\n", .{ destination, id, destination });
}

/// Lists manifests at `root` and in its immediate child directories in stable ID/path order.
/// Invalid manifests are included with a diagnostic so one bad plugin does not hide its neighbors.
pub fn listLocal(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var paths: std.ArrayList([]const u8) = .empty;
    const root_manifest = try std.fs.path.join(arena, &.{ root, manifest_name });
    if (std.Io.Dir.cwd().access(io, root_manifest, .{})) |_| {
        try paths.append(arena, root_manifest);
    } else |_| {}

    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const child_manifest = try std.fs.path.join(arena, &.{ root, entry.name, manifest_name });
        if (std.Io.Dir.cwd().access(io, child_manifest, .{})) |_| {
            try paths.append(arena, child_manifest);
        } else |_| {}
    }

    var plugins: std.ArrayList(LocalPlugin) = .empty;
    for (paths.items) |path| {
        const contents = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(512 * 1024)) catch |err| {
            try plugins.append(arena, .{ .id = "", .name = "", .version = "", .path = path, .invalid = @errorName(err) });
            continue;
        };
        const parsed = manifest.parse(arena, contents) catch |err| {
            try plugins.append(arena, .{ .id = "", .name = "", .version = "", .path = path, .invalid = @errorName(err) });
            continue;
        };
        try plugins.append(arena, .{ .id = parsed.id, .name = parsed.name, .version = parsed.version, .path = path });
    }

    std.mem.sort(LocalPlugin, plugins.items, {}, lessThan);
    if (plugins.items.len == 0) {
        std.debug.print("No local plugin manifests found in '{s}'.\n", .{root});
        return;
    }
    std.debug.print("Local plugins in '{s}':\n", .{root});
    for (plugins.items) |plugin| {
        if (plugin.invalid) |reason| {
            std.debug.print("  [invalid: {s}] {s}\n", .{ reason, plugin.path });
        } else {
            std.debug.print("  {s:<32} {s:<20} {s}  ({s})\n", .{ plugin.id, plugin.version, plugin.name, plugin.path });
        }
    }
}

fn lessThan(_: void, a: LocalPlugin, b: LocalPlugin) bool {
    if (a.invalid == null and b.invalid != null) return true;
    if (a.invalid != null and b.invalid == null) return false;
    if (a.invalid == null and b.invalid == null) {
        const by_id = std.mem.order(u8, a.id, b.id);
        if (by_id != .eq) return by_id == .lt;
    }
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn renderManifest(allocator: std.mem.Allocator, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\[plugin]
        \\id = "{s}"
        \\name = "{s}"
        \\version = "0.1.0"
        \\
        \\[compatibility]
        \\engine = "0.3.x"
        \\
        \\[entrypoints]
        \\runtime = "src/plugin.zig"
        \\
        \\[features]
        \\headless = true
        \\
        \\rendering = false
        \\
        \\
    , .{ id, id });
}

fn renderSource(allocator: std.mem.Allocator, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\//! Static plugin starter. Add zengy to build.zig.zon before importing `engine`.
        \\const engine = @import("engine");
        \\
        \\pub const Plugin = struct {{
        \\    /// Stable identity, also declared in zengy.plugin.toml.
        \\    pub const id = "{s}";
        \\
        \\    /// Register plugin-owned components, resources, and systems here.
        \\    pub fn build(app: *engine.App) !void {{
        \\        _ = app;
        \\    }}
        \\}};
        \\
    , .{id});
}

fn renderBuildZig(allocator: std.mem.Allocator) ![]const u8 {
    return allocator.dupe(u8,
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const zengy = b.dependency("zengy", .{ .target = target, .optimize = optimize });
        \\
        \\    const plugin_module = b.addModule("plugin", .{
        \\        .root_source_file = b.path("src/plugin.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    });
        \\    plugin_module.addImport("engine", zengy.module("engine"));
        \\
        \\    const plugin_object = b.addObject(.{ .name = "plugin", .root_module = plugin_module });
        \\    b.getInstallStep().dependOn(&plugin_object.step);
        \\
        \\    const plugin_tests = b.addTest(.{ .root_module = plugin_module });
        \\    const run_plugin_tests = b.addRunArtifact(plugin_tests);
        \\    const test_step = b.step("test", "Run plugin unit tests");
        \\    test_step.dependOn(&run_plugin_tests.step);
        \\}
        \\
    );
}

pub fn renderManagedBuildZon(allocator: std.mem.Allocator, id: []const u8) ![]const u8 {
    return renderBuildZonWithManifest(allocator, id, "zengy.toml");
}

fn renderBuildZon(allocator: std.mem.Allocator, id: []const u8) ![]const u8 {
    return renderBuildZonWithManifest(allocator, id, "zengy.plugin.toml");
}

fn renderBuildZonWithManifest(allocator: std.mem.Allocator, id: []const u8, metadata: []const u8) ![]const u8 {
    const package_name = try allocator.alloc(u8, "plugin_".len + id.len);
    defer allocator.free(package_name);
    @memcpy(package_name[0.."plugin_".len], "plugin_");
    for (id, 0..) |c, index| package_name["plugin_".len + index] = if (c == '.' or c == '-') '_' else c;
    const package_id_hash = std.hash.Wyhash.hash(0x706c7567696e5f31, id);
    const fingerprint_id: u32 = @intCast(package_id_hash % 0xfffffffe + 1);
    const fingerprint_checksum: u32 = std.hash.Crc32.hash(package_name);
    const fingerprint: u64 = (@as(u64, fingerprint_checksum) << 32) | fingerprint_id;
    return std.fmt.allocPrint(allocator,
        \\.{{
        \\    .name = .{s},
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x{x},
        \\    .minimum_zig_version = "0.17.1",
        \\    .dependencies = .{{}},
        \\    .paths = .{{ "build.zig", "build.zig.zon", "{s}", "src" }},
        \\}}
        \\
    , .{ package_name, fingerprint, metadata });
}

fn writeNewFile(io: std.Io, path: []const u8, contents: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
}

test "plugin scaffold metadata is valid and source declares matching identity" {
    const allocator = std.testing.allocator;
    const generated = try renderManifest(allocator, "community.inventory");
    defer allocator.free(generated);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const parsed = try manifest.parse(arena_state.allocator(), generated);
    try std.testing.expectEqualStrings("community.inventory", parsed.id);
    try std.testing.expectEqualStrings("src/plugin.zig", parsed.runtime_entry);

    const source = try renderSource(allocator, parsed.id);
    defer allocator.free(source);
    try std.testing.expect(std.mem.indexOf(u8, source, "pub const id = \"community.inventory\";") != null);

    const build_zig = try renderBuildZig(allocator);
    defer allocator.free(build_zig);
    try std.testing.expect(std.mem.indexOf(u8, build_zig, "b.dependency(\"zengy\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, build_zig, "b.addModule(\"plugin\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, build_zig, "b.addTest") != null);

    const build_zon = try renderBuildZon(allocator, parsed.id);
    defer allocator.free(build_zon);
    try validateZon(allocator, build_zon);
    try std.testing.expect(!(try hasDependency(allocator, build_zon, "zengy")));
}

test "plugin listing sorts by identity and keeps invalid entries last" {
    var plugins = [_]LocalPlugin{
        .{ .id = "", .name = "", .version = "", .path = "broken/zengy.plugin.toml", .invalid = "InvalidValue" },
        .{ .id = "z.example", .name = "Z", .version = "1.0.0", .path = "z/zengy.plugin.toml" },
        .{ .id = "a.example", .name = "A", .version = "1.0.0", .path = "a/zengy.plugin.toml" },
    };
    std.mem.sort(LocalPlugin, &plugins, {}, lessThan);
    try std.testing.expectEqualStrings("a.example", plugins[0].id);
    try std.testing.expectEqualStrings("z.example", plugins[1].id);
    try std.testing.expect(plugins[2].invalid != null);
}

test "plugin scaffold validates the identity before writing" {
    try std.testing.expectError(error.InvalidPluginId, scaffold(std.testing.allocator, undefined, "../inventory", "unused-plugin-test-path"));
}

test "dependency names follow Zig identifier syntax" {
    try std.testing.expect(isZigIdentifier("inventory_plugin"));
    try std.testing.expect(!isZigIdentifier("community.inventory"));
    try std.testing.expect(!isZigIdentifier("2plugin"));
}

test "plugin dependency removal preserves other Zig package dependencies" {
    const source =
        \\.{
        \\    .name = .game,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x1234,
        \\    .dependencies = .{
        \\        // Keep this dependency.
        \\        .engine = .{ .url = "git+https://example.test/zengy", .hash = "abc" },
        \\        .inventory_plugin = .{
        \\            .url = "git+https://example.test/inventory",
        \\            .hash = "def",
        \\        },
        \\    },
        \\    .paths = .{ "build.zig", "build.zig.zon" },
        \\}
    ;
    const updated = try removeDependencyField(std.testing.allocator, source, "inventory_plugin");
    defer std.testing.allocator.free(updated);
    try validateZon(std.testing.allocator, updated);
    try std.testing.expect(try hasDependency(std.testing.allocator, updated, "engine"));
    try std.testing.expect(!(try hasDependency(std.testing.allocator, updated, "inventory_plugin")));
}

test "plugin dependency removal rejects invalid manifests and missing names" {
    try std.testing.expectError(error.PluginDependencyNotFound, removeDependencyField(std.testing.allocator, ".{ .dependencies = .{ .engine = .{ .url = \"x\", .hash = \"y\" }, }, }", "missing"));
    try std.testing.expectError(error.InvalidBuildManifest, removeDependencyField(std.testing.allocator, "not zon", "engine"));
}

test "local path dependency insertion supports an empty dependency table and round trips removal" {
    const source =
        \\.{
        \\    .name = .consumer,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x1234,
        \\    .dependencies = .{},
        \\    .paths = .{ "build.zig.zon" },
        \\}
    ;
    const inserted = try addPathDependencyField(std.testing.allocator, source, "inventory_plugin", "../plugins/inventory");
    defer std.testing.allocator.free(inserted);
    try validateZon(std.testing.allocator, inserted);
    try std.testing.expect(try hasDependency(std.testing.allocator, inserted, "inventory_plugin"));
    try std.testing.expect(std.mem.indexOf(u8, inserted, ".path = \"../plugins/inventory\"") != null);

    const removed = try removeDependencyField(std.testing.allocator, inserted, "inventory_plugin");
    defer std.testing.allocator.free(removed);
    try std.testing.expect(!(try hasDependency(std.testing.allocator, removed, "inventory_plugin")));
}

test "local path dependency insertion preserves existing fields and escapes paths" {
    const source =
        \\.{
        \\    .name = .consumer,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x1234,
        \\    .dependencies = .{
        \\        .engine = .{ .url = "git+https://example.test/zengy", .hash = "abc" },
        \\    },
        \\    .paths = .{ "build.zig.zon" },
        \\}
    ;
    const inserted = try addPathDependencyField(std.testing.allocator, source, "quoted_plugin", "..\\plugins\\quoted \"name\"");
    defer std.testing.allocator.free(inserted);
    try validateZon(std.testing.allocator, inserted);
    try std.testing.expect(try hasDependency(std.testing.allocator, inserted, "engine"));
    try std.testing.expect(try hasDependency(std.testing.allocator, inserted, "quoted_plugin"));
    try std.testing.expect(std.mem.indexOf(u8, inserted, ".path = \"../plugins/quoted \\\"name\\\"\"") != null);
}

test "local path dependency insertion rejects duplicate and invalid names" {
    const source =
        \\.{
        \\    .name = .consumer,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x1234,
        \\    .dependencies = .{ .existing = .{ .path = "../plugin" } },
        \\    .paths = .{ "build.zig.zon" },
        \\}
    ;
    try std.testing.expectError(error.PluginDependencyAlreadyExists, addPathDependencyField(std.testing.allocator, source, "existing", "../plugin"));
    try std.testing.expectError(error.InvalidDependencyName, addPathDependencyField(std.testing.allocator, source, "bad.name", "../plugin"));
    const absolute = if (@import("builtin").os.tag == .windows) "C:/absolute/sdk" else "/absolute/sdk";
    try std.testing.expectError(error.LocalSdkDifferentVolume, addPathDependencyField(std.testing.allocator, source, "sdk", absolute));
}

test "plugin scaffold creates metadata and source in a new directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const destination = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/inventory-plugin", .{tmp.sub_path});
    defer std.testing.allocator.free(destination);

    try scaffold(std.testing.allocator, std.testing.io, "community.inventory", destination);
    const metadata_path = try std.fs.path.join(std.testing.allocator, &.{ destination, manifest_name });
    defer std.testing.allocator.free(metadata_path);
    const metadata_text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, metadata_path, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(metadata_text);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try manifest.parse(arena_state.allocator(), metadata_text);
    try std.testing.expectEqualStrings("community.inventory", parsed.id);

    const source_path = try std.fs.path.join(std.testing.allocator, &.{ destination, "src", "plugin.zig" });
    defer std.testing.allocator.free(source_path);
    const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, source_path, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(source);
    try std.testing.expect(std.mem.indexOf(u8, source, "pub const id = \"community.inventory\";") != null);

    const build_path = try std.fs.path.join(std.testing.allocator, &.{ destination, "build.zig" });
    defer std.testing.allocator.free(build_path);
    const build_zig = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, build_path, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(build_zig);
    try std.testing.expect(std.mem.indexOf(u8, build_zig, "b.dependency(\"zengy\"") != null);

    const zon_path = try std.fs.path.join(std.testing.allocator, &.{ destination, build_manifest_name });
    defer std.testing.allocator.free(zon_path);
    const build_zon = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, zon_path, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(build_zon);
    try validateZon(std.testing.allocator, build_zon);
}

test "SDK root version ignores nested version declarations" {
    const a = std.testing.allocator;
    const source =
        \\.{ .dependencies = .{ .other = .{ .version = "99.0.0" } }, .version = "0.3.0" }
    ;
    try std.testing.expect(try rootVersionMatches(a, source, "0.3.0"));
    try std.testing.expect(!try rootVersionMatches(a, source, "99.0.0"));
    try std.testing.expect(std.mem.startsWith(u8, try dependencyDeclaration(a, source, "other"), ".other ="));
}
