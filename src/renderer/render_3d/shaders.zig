//! Shader assets, `.wesl`/`.wgsl` loaders, and CPU-side WESL → WGSL linker.
//!
//! Supports WESL modular imports (`import zengy::pbr::surface;`,
//! `import super::common::noise;`, `import path::{a, b as c};`),
//! conditional compilation (`@if(FLAG)`, `@if(!FLAG)`, `&&`, `||`),
//! and legacy `#import "URI"` directives.
//!
//! Composition runs deterministically on CPU (headless-safe) and records a
//! `LineMapping` table from generated WGSL lines back to original source URIs
//! and line numbers for diagnostics.

const std = @import("std");
const assets = @import("assets");
pub const builtin = @import("wesl_library.zig");

/// Source format of a shader asset.
pub const ShaderFormat = enum { wesl, wgsl };

/// Decoded WESL/WGSL shader asset stored in `AssetService`.
pub const ShaderAsset = struct {
    source: []u8,
    uri: []u8,
    format: ShaderFormat = .wesl,
    allocator: std.mem.Allocator,

    /// Frees owned source and URI buffers.
    pub fn deinit(self: *ShaderAsset) void {
        self.allocator.free(self.source);
        self.allocator.free(self.uri);
    }
};

/// Typed handle to a `ShaderAsset`.
pub const ShaderHandle = assets.TypedAssetHandle(ShaderAsset);

/// Set of active feature flags used to evaluate WESL `@if(...)` directives.
pub const ShaderFeatureSet = struct {
    flags: []const []const u8 = &.{},

    /// Returns true if `name` is present in `flags`.
    pub fn has(self: ShaderFeatureSet, name: []const u8) bool {
        for (self.flags) |f| {
            if (std.mem.eql(u8, f, name)) return true;
        }
        return false;
    }
};

/// Maps a contiguous range of lines in generated WGSL back to its origin.
pub const LineMapping = struct {
    composed_start_line: u32,
    line_count: u32,
    source_uri: []const u8,
    source_start_line: u32,
};

/// Result of linking a root WESL/WGSL shader and its dependencies into standard WGSL.
pub const ComposedShader = struct {
    allocator: std.mem.Allocator,
    source: []u8,
    line_map: []LineMapping,
    dependencies: [][]u8,

    /// Frees the generated WGSL source, line map, and dependency URI list.
    pub fn deinit(self: *ComposedShader) void {
        self.allocator.free(self.source);
        for (self.line_map) |m| self.allocator.free(m.source_uri);
        self.allocator.free(self.line_map);
        for (self.dependencies) |d| self.allocator.free(d);
        self.allocator.free(self.dependencies);
    }

    /// Maps a 1-based line number in `source` back to `(uri, line)`.
    pub fn mapLine(self: *const ComposedShader, composed_line: u32) ?struct { uri: []const u8, line: u32 } {
        for (self.line_map) |m| {
            if (composed_line >= m.composed_start_line and composed_line < m.composed_start_line + m.line_count) {
                const offset = composed_line - m.composed_start_line;
                return .{ .uri = m.source_uri, .line = m.source_start_line + offset };
            }
        }
        return null;
    }
};

/// Callback used by `compose` / `composeWithFeatures` to fetch shader source for a canonical URI.
pub const SourceResolver = struct {
    ctx: *anyopaque,
    resolve_fn: *const fn (ctx: *anyopaque, uri: []const u8) ?[]const u8,

    pub fn resolve(self: SourceResolver, uri: []const u8) ?[]const u8 {
        return self.resolve_fn(self.ctx, uri);
    }
};

/// In-memory registry for embedded engine (`zengy::...`) and extension shader modules.
pub const ShaderLibrary = struct {
    allocator: std.mem.Allocator,
    entries: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) ShaderLibrary {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ShaderLibrary) void {
        var it = self.entries.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.entries.deinit(self.allocator);
    }

    /// Registers or replaces a shader module source under `uri` (e.g. `"zengy://pbr/surface.wesl"`).
    pub fn register(self: *ShaderLibrary, uri: []const u8, source: []const u8) !void {
        if (self.entries.getEntry(uri)) |existing| {
            const copy = try self.allocator.dupe(u8, source);
            self.allocator.free(existing.value_ptr.*);
            existing.value_ptr.* = copy;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(key_copy);
        const val_copy = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(val_copy);
        try self.entries.put(self.allocator, key_copy, val_copy);
    }

    pub fn get(self: *const ShaderLibrary, uri: []const u8) ?[]const u8 {
        return self.entries.get(uri);
    }

    pub fn asResolver(self: *const ShaderLibrary) SourceResolver {
        return .{ .ctx = @ptrCast(@constCast(self)), .resolve_fn = resolveCallback };
    }

    fn resolveCallback(raw: *anyopaque, uri: []const u8) ?[]const u8 {
        const self: *const ShaderLibrary = @ptrCast(@alignCast(raw));
        return self.get(uri);
    }
};

/// Resolves `#import "URI"` or WESL `package::` / `super::` / `zengy::` import paths.
pub fn resolveImportUri(allocator: std.mem.Allocator, importer_uri: []const u8, import_uri: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, import_uri, "://") != null) {
        return allocator.dupe(u8, import_uri);
    }
    const last_slash = std.mem.lastIndexOfScalar(u8, importer_uri, '/');
    const base_dir = if (last_slash) |idx| importer_uri[0 .. idx + 1] else "";
    if (base_dir.len == 0) {
        return allocator.dupe(u8, import_uri);
    }

    const scheme_end = if (std.mem.indexOf(u8, base_dir, "://")) |s| s + 3 else 0;
    const prefix = base_dir[0..scheme_end];
    const rel_base = base_dir[scheme_end..];

    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);

    var it_base = std.mem.splitScalar(u8, rel_base, '/');
    while (it_base.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segments.items.len > 0) _ = segments.pop();
        } else {
            try segments.append(allocator, seg);
        }
    }

    var it_imp = std.mem.splitScalar(u8, import_uri, '/');
    while (it_imp.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segments.items.len > 0) _ = segments.pop();
        } else {
            try segments.append(allocator, seg);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, prefix);
    for (segments.items, 0..) |seg, i| {
        if (i > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, seg);
    }
    return out.toOwnedSlice(allocator);
}

/// Converts a WESL module path (`zengy::pbr::lighting` or `super::common::noise`) to a URI.
pub fn weslPathToUri(allocator: std.mem.Allocator, importer_uri: []const u8, mod_path: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, mod_path, " \t;");
    if (std.mem.startsWith(u8, trimmed, "zengy::")) {
        const rest = trimmed["zengy::".len..];
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "zengy://");
        for (rest) |ch| {
            if (ch == ':') continue;
            try out.append(allocator, ch);
        }
        // Replace "::" boundaries properly.
        out.clearRetainingCapacity();
        try out.appendSlice(allocator, "zengy://");
        var it = std.mem.splitSequence(u8, rest, "::");
        var first = true;
        while (it.next()) |seg| {
            if (!first) try out.append(allocator, '/');
            first = false;
            try out.appendSlice(allocator, seg);
        }
        try out.appendSlice(allocator, ".wesl");
        return out.toOwnedSlice(allocator);
    }
    if (std.mem.startsWith(u8, trimmed, "package::")) {
        const rest = trimmed["package::".len..];
        var rel: std.ArrayList(u8) = .empty;
        defer rel.deinit(allocator);
        var it = std.mem.splitSequence(u8, rest, "::");
        var first = true;
        while (it.next()) |seg| {
            if (!first) try rel.append(allocator, '/');
            first = false;
            try rel.appendSlice(allocator, seg);
        }
        try rel.appendSlice(allocator, ".wesl");
        const scheme_end = if (std.mem.indexOf(u8, importer_uri, "://")) |s| s + 3 else 0;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, importer_uri[0..scheme_end]);
        try out.appendSlice(allocator, rel.items);
        return out.toOwnedSlice(allocator);
    }
    if (std.mem.startsWith(u8, trimmed, "super::")) {
        var rel: std.ArrayList(u8) = .empty;
        defer rel.deinit(allocator);
        var rest = trimmed;
        while (std.mem.startsWith(u8, rest, "super::")) {
            try rel.appendSlice(allocator, "../");
            rest = rest["super::".len..];
        }
        var it = std.mem.splitSequence(u8, rest, "::");
        var first = true;
        while (it.next()) |seg| {
            if (!first) try rel.append(allocator, '/');
            first = false;
            try rel.appendSlice(allocator, seg);
        }
        try rel.appendSlice(allocator, ".wesl");
        return resolveImportUri(allocator, importer_uri, rel.items);
    }
    // Local relative module path (`a::b`).
    var rel: std.ArrayList(u8) = .empty;
    defer rel.deinit(allocator);
    var it = std.mem.splitSequence(u8, trimmed, "::");
    var first = true;
    while (it.next()) |seg| {
        if (!first) try rel.append(allocator, '/');
        first = false;
        try rel.appendSlice(allocator, seg);
    }
    try rel.appendSlice(allocator, ".wesl");
    return resolveImportUri(allocator, importer_uri, rel.items);
}

/// Parses `#import "URI"` or WESL `import path::...;` if `line` is an import statement.
pub fn parseImportLine(allocator: std.mem.Allocator, importer_uri: []const u8, line: []const u8) !?[]u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, trimmed, "#import")) {
        const rest = std.mem.trimStart(u8, trimmed["#import".len..], " \t");
        if (rest.len < 2 or rest[0] != '"') return null;
        const end_quote = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
        const uri = rest[1..end_quote];
        const trailing = std.mem.trim(u8, rest[end_quote + 1 ..], " \t");
        if (trailing.len > 0 and !std.mem.startsWith(u8, trailing, "//")) return null;
        return try resolveImportUri(allocator, importer_uri, uri);
    }
    if (std.mem.startsWith(u8, trimmed, "import ") or std.mem.startsWith(u8, trimmed, "import\t")) {
        var rest = std.mem.trimStart(u8, trimmed["import".len..], " \t");
        if (std.mem.indexOf(u8, rest, "//")) |cmt| {
            rest = std.mem.trimEnd(u8, rest[0..cmt], " \t");
        }
        rest = std.mem.trimEnd(u8, rest, " \t;");
        if (rest.len == 0) return null;
        // Strip optional `::{item1, item2}` or `::item`? Keep module path before `::{` if braced.
        const mod_part = if (std.mem.indexOf(u8, rest, "::{")) |brace|
            rest[0..brace]
        else if (std.mem.indexOf(u8, rest, " as ")) |as_idx|
            rest[0..as_idx]
        else
            rest;
        return try weslPathToUri(allocator, importer_uri, mod_part);
    }
    return null;
}

/// Evaluates a WESL `@if(EXPR)` boolean expression against `features`.
/// Supports `!FLAG`, nested parentheses `(A || B) && C`, `&&`, and `||`.
pub fn evalFeatureExpr(expr: []const u8, features: ShaderFeatureSet) bool {
    var trimmed = std.mem.trim(u8, expr, " \t");
    if (trimmed.len == 0) return false;
    // Strip outer balanced parentheses if they wrap the entire expression.
    while (trimmed.len >= 2 and trimmed[0] == '(' and trimmed[trimmed.len - 1] == ')') {
        var depth: i32 = 0;
        var wraps_all = true;
        for (trimmed, 0..) |ch, i| {
            if (ch == '(') depth += 1 else if (ch == ')') depth -= 1;
            if (depth == 0 and i + 1 < trimmed.len) {
                wraps_all = false;
                break;
            }
        }
        if (!wraps_all) break;
        trimmed = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t");
    }
    if (trimmed.len == 0) return false;

    // Split on top-level `||` first (lowest precedence).
    var depth: i32 = 0;
    var i: usize = 0;
    var start: usize = 0;
    var has_or = false;
    while (i < trimmed.len) : (i += 1) {
        if (trimmed[i] == '(') depth += 1 else if (trimmed[i] == ')') depth -= 1;
        if (depth == 0 and i + 1 < trimmed.len and trimmed[i] == '|' and trimmed[i + 1] == '|') {
            has_or = true;
            if (evalFeatureExpr(trimmed[start..i], features)) return true;
            start = i + 2;
            i += 1;
        }
    }
    if (has_or) return evalFeatureExpr(trimmed[start..], features);

    // Split on top-level `&&`.
    depth = 0;
    i = 0;
    start = 0;
    var has_and = false;
    while (i < trimmed.len) : (i += 1) {
        if (trimmed[i] == '(') depth += 1 else if (trimmed[i] == ')') depth -= 1;
        if (depth == 0 and i + 1 < trimmed.len and trimmed[i] == '&' and trimmed[i + 1] == '&') {
            has_and = true;
            if (!evalFeatureExpr(trimmed[start..i], features)) return false;
            start = i + 2;
            i += 1;
        }
    }
    if (has_and) return evalFeatureExpr(trimmed[start..], features);

    if (trimmed[0] == '!') {
        return !evalFeatureExpr(trimmed[1..], features);
    }
    return features.has(trimmed);
}

fn parseAtIfDirective(line: []const u8) ?struct { expr: []const u8, rest: []const u8 } {
    const trimmed = std.mem.trimStart(u8, line, " \t\r");
    if (!std.mem.startsWith(u8, trimmed, "@if")) return null;
    const after_kw = std.mem.trimStart(u8, trimmed["@if".len..], " \t");
    if (after_kw.len == 0 or after_kw[0] != '(') return null;
    var depth: i32 = 0;
    var close_paren: ?usize = null;
    for (after_kw, 0..) |ch, idx| {
        if (ch == '(') depth += 1 else if (ch == ')') {
            depth -= 1;
            if (depth == 0) {
                close_paren = idx;
                break;
            }
        }
    }
    const end_idx = close_paren orelse return null;
    return .{
        .expr = after_kw[1..end_idx],
        .rest = std.mem.trimStart(u8, after_kw[end_idx + 1 ..], " \t"),
    };
}

/// Composes `root_uri` with default empty features.
pub fn compose(
    allocator: std.mem.Allocator,
    root_uri: []const u8,
    resolver: SourceResolver,
) !ComposedShader {
    return composeWithFeatures(allocator, root_uri, resolver, .{});
}

/// Links `root_uri` and all transitive WESL/`#import` dependencies into standard WGSL,
/// evaluating `@if(...)` conditional compilation against `features`.
pub fn composeWithFeatures(
    allocator: std.mem.Allocator,
    root_uri: []const u8,
    resolver: SourceResolver,
    features: ShaderFeatureSet,
) !ComposedShader {
    var out_src: std.ArrayList(u8) = .empty;
    errdefer out_src.deinit(allocator);

    var line_map: std.ArrayList(LineMapping) = .empty;
    errdefer {
        for (line_map.items) |m| allocator.free(m.source_uri);
        line_map.deinit(allocator);
    }

    var deps: std.ArrayList([]u8) = .empty;
    errdefer {
        for (deps.items) |d| allocator.free(d);
        deps.deinit(allocator);
    }

    var visited = std.StringHashMap(void).init(allocator);
    defer visited.deinit();

    var active = std.StringHashMap(void).init(allocator);
    defer active.deinit();

    var composed_line: u32 = 1;
    try composeRecursive(
        allocator,
        root_uri,
        resolver,
        features,
        &out_src,
        &line_map,
        &deps,
        &visited,
        &active,
        &composed_line,
        true,
    );

    const src_slice = try out_src.toOwnedSlice(allocator);
    errdefer allocator.free(src_slice);
    const lm_slice = try line_map.toOwnedSlice(allocator);
    errdefer {
        for (lm_slice) |m| allocator.free(m.source_uri);
        allocator.free(lm_slice);
    }
    const deps_slice = try deps.toOwnedSlice(allocator);

    return .{
        .allocator = allocator,
        .source = src_slice,
        .line_map = lm_slice,
        .dependencies = deps_slice,
    };
}

const Delimiters = struct {
    open: i32 = 0,
    close: i32 = 0,
    semicolon: bool = false,
    block_depth: usize = 0,

    fn scan(self: *Delimiters, line: []const u8) void {
        var i: usize = 0;
        while (i < line.len) {
            const pair = if (i + 1 < line.len) line[i .. i + 2] else "";
            if (self.block_depth > 0) {
                if (std.mem.eql(u8, pair, "/*")) {
                    self.block_depth += 1;
                    i += 2;
                } else if (std.mem.eql(u8, pair, "*/")) {
                    self.block_depth -= 1;
                    i += 2;
                } else i += 1;
                continue;
            }
            if (std.mem.eql(u8, pair, "//")) break;
            if (std.mem.eql(u8, pair, "/*")) {
                self.block_depth = 1;
                i += 2;
                continue;
            }
            switch (line[i]) {
                '{' => self.open += 1,
                '}' => self.close += 1,
                ';' => self.semicolon = true,
                else => {},
            }
            i += 1;
        }
    }
};

fn composeRecursive(
    allocator: std.mem.Allocator,
    uri: []const u8,
    resolver: SourceResolver,
    features: ShaderFeatureSet,
    out_src: *std.ArrayList(u8),
    line_map: *std.ArrayList(LineMapping),
    deps: *std.ArrayList([]u8),
    visited: *std.StringHashMap(void),
    active: *std.StringHashMap(void),
    composed_line: *u32,
    is_root: bool,
) !void {
    if (active.contains(uri)) return error.ShaderImportCycle;
    if (visited.contains(uri)) return;

    const src = resolver.resolve(uri) orelse return error.ShaderImportNotFound;

    const active_key = try allocator.dupe(u8, uri);
    defer allocator.free(active_key);
    try active.put(active_key, {});
    defer _ = active.remove(active_key);

    if (!is_root) {
        const dep_copy = try allocator.dupe(u8, uri);
        var in_deps = false;
        errdefer if (!in_deps) allocator.free(dep_copy);
        try visited.put(dep_copy, {});
        try deps.append(allocator, dep_copy);
        in_deps = true;
    }

    var src_line: u32 = 1;
    var chunk_start_composed: u32 = composed_line.*;
    var chunk_start_src: u32 = 1;
    var chunk_lines: u32 = 0;

    // `@if` conditional skipping state.
    var skipping = false;
    var skip_brace_depth: i32 = 0;
    var skip_wait_open = false;
    var skip_block_depth: usize = 0;

    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        if (skipping) {
            var b = Delimiters{ .block_depth = skip_block_depth };
            b.scan(line);
            skip_block_depth = b.block_depth;
            if (skip_wait_open) {
                if (b.open > 0) {
                    skip_wait_open = false;
                    skip_brace_depth += b.open - b.close;
                    if (skip_brace_depth <= 0) skipping = false;
                } else if (b.semicolon) {
                    skipping = false;
                    skip_wait_open = false;
                }
            } else {
                skip_brace_depth += b.open - b.close;
                if (skip_brace_depth <= 0) skipping = false;
            }
            if (!skipping) {
                chunk_start_composed = composed_line.*;
                chunk_start_src = src_line + 1;
            }
            src_line += 1;
            continue;
        }

        if (parseAtIfDirective(line)) |at_if| {
            if (chunk_lines > 0) {
                const map_uri = try allocator.dupe(u8, uri);
                errdefer allocator.free(map_uri);
                try line_map.append(allocator, .{
                    .composed_start_line = chunk_start_composed,
                    .line_count = chunk_lines,
                    .source_uri = map_uri,
                    .source_start_line = chunk_start_src,
                });
                chunk_lines = 0;
            }
            const keep = evalFeatureExpr(at_if.expr, features);
            if (keep) {
                if (at_if.rest.len > 0) {
                    try out_src.appendSlice(allocator, at_if.rest);
                    try out_src.append(allocator, '\n');
                    chunk_start_composed = composed_line.*;
                    chunk_start_src = src_line;
                    chunk_lines = 1;
                    composed_line.* += 1;
                } else {
                    chunk_start_composed = composed_line.*;
                    chunk_start_src = src_line + 1;
                }
            } else {
                var b = Delimiters{};
                b.scan(at_if.rest);
                skip_block_depth = b.block_depth;
                if (b.open > 0) {
                    skip_brace_depth = b.open - b.close;
                    if (skip_brace_depth > 0) {
                        skipping = true;
                        skip_wait_open = false;
                    }
                } else if (!b.semicolon) {
                    skipping = true;
                    skip_wait_open = true;
                    skip_brace_depth = 0;
                }
                chunk_start_composed = composed_line.*;
                chunk_start_src = src_line + 1;
            }
            src_line += 1;
            continue;
        }

        if (try parseImportLine(allocator, uri, line)) |resolved| {
            defer allocator.free(resolved);
            if (chunk_lines > 0) {
                const map_uri = try allocator.dupe(u8, uri);
                errdefer allocator.free(map_uri);
                try line_map.append(allocator, .{
                    .composed_start_line = chunk_start_composed,
                    .line_count = chunk_lines,
                    .source_uri = map_uri,
                    .source_start_line = chunk_start_src,
                });
                chunk_lines = 0;
            }
            try composeRecursive(
                allocator,
                resolved,
                resolver,
                features,
                out_src,
                line_map,
                deps,
                visited,
                active,
                composed_line,
                false,
            );
            chunk_start_composed = composed_line.*;
            chunk_start_src = src_line + 1;
        } else {
            try out_src.appendSlice(allocator, line);
            try out_src.append(allocator, '\n');
            composed_line.* += 1;
            chunk_lines += 1;
        }
        src_line += 1;
    }

    if (chunk_lines > 0) {
        const map_uri = try allocator.dupe(u8, uri);
        errdefer allocator.free(map_uri);
        try line_map.append(allocator, .{
            .composed_start_line = chunk_start_composed,
            .line_count = chunk_lines,
            .source_uri = map_uri,
            .source_start_line = chunk_start_src,
        });
    }
}

/// AssetLoader for `.wesl` and `.wgsl` files registered with `AssetService`.
pub const ShaderAssetLoader = struct {
    pub const wesl_vtable: assets.AssetLoaderVTable = .{ .load = loadWesl };
    pub const wgsl_vtable: assets.AssetLoaderVTable = .{ .load = loadWgsl };

    /// Registers both `.wesl` and `.wgsl` loaders on `service` under `owner_id`.
    pub fn register(service: *assets.AssetService, owner_id: u64) !void {
        errdefer _ = service.unregisterLoadersByOwner(owner_id);
        try service.registerLoader(.{
            .id = "zengy.shader.wesl",
            .extension = "wesl",
            .owner_id = owner_id,
            .vtable = &wesl_vtable,
        });
        try service.registerLoader(.{
            .id = "zengy.shader.wgsl",
            .extension = "wgsl",
            .owner_id = owner_id,
            .vtable = &wgsl_vtable,
        });
    }

    fn loadWesl(ctx: *assets.AssetLoadContext, source: []const u8) anyerror!void {
        return loadWithFormat(ctx, source, .wesl);
    }

    fn loadWgsl(ctx: *assets.AssetLoadContext, source: []const u8) anyerror!void {
        return loadWithFormat(ctx, source, .wgsl);
    }

    fn loadWithFormat(ctx: *assets.AssetLoadContext, source: []const u8, format: ShaderFormat) !void {
        const a = ctx.allocator;
        const src_copy = try a.dupe(u8, source);
        errdefer a.free(src_copy);
        const uri_copy = try a.dupe(u8, ctx.uri);
        errdefer a.free(uri_copy);
        try ctx.setPrimaryTyped(ShaderAsset, "shader/source", .{
            .source = src_copy,
            .uri = uri_copy,
            .format = format,
            .allocator = a,
        });
    }
};

/// A validated composed shader kept alive until a replacement succeeds.
pub const ReloadableShader = struct {
    root: []const u8,
    flags: []const []const u8,
    composed: ComposedShader,
    revision: u64 = 1,
    dirty: bool = false,
};

pub const ShaderReloadReport = struct {
    updated: usize = 0,
    failed: usize = 0,
};

/// Owns shader sources and tracks transitive imports for incremental recomposition.
/// Route source changes through updateSource. The optional validator can compile a candidate
/// before publication. Its arguments are borrowed only for the duration of the call.
pub const ShaderReloadCache = struct {
    allocator: std.mem.Allocator,
    library: ShaderLibrary,
    shaders: std.ArrayList(ReloadableShader) = .empty,
    pub const Validator = *const fn (?*anyopaque, usize, *const ComposedShader) bool;

    pub fn init(allocator: std.mem.Allocator) ShaderReloadCache {
        return .{ .allocator = allocator, .library = ShaderLibrary.init(allocator) };
    }

    pub fn deinit(self: *ShaderReloadCache) void {
        for (self.shaders.items) |*shader| {
            shader.composed.deinit();
            self.allocator.free(shader.root);
            for (shader.flags) |flag| self.allocator.free(flag);
            self.allocator.free(shader.flags);
        }
        self.shaders.deinit(self.allocator);
        self.library.deinit();
    }

    /// Adds a root and copies its feature flags. The returned index remains stable.
    pub fn add(self: *ShaderReloadCache, root: []const u8, features: ShaderFeatureSet) !usize {
        const root_copy = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(root_copy);
        const flags = try self.allocator.alloc([]const u8, features.flags.len);
        var copied: usize = 0;
        errdefer {
            for (flags[0..copied]) |flag| self.allocator.free(flag);
            self.allocator.free(flags);
        }
        for (features.flags, 0..) |flag, i| {
            flags[i] = try self.allocator.dupe(u8, flag);
            copied += 1;
        }
        var composed = try composeWithFeatures(self.allocator, root, self.library.asResolver(), .{ .flags = flags });
        errdefer composed.deinit();
        const index = self.shaders.items.len;
        try self.shaders.append(self.allocator, .{ .root = root_copy, .flags = flags, .composed = composed });
        return index;
    }

    /// Feed an asset lifecycle event into the cache. Non-shader events are ignored.
    pub fn processAssetEvent(self: *ShaderReloadCache, service: *const assets.AssetService, event: assets.AssetEvent, validator: ?Validator, context: ?*anyopaque) !ShaderReloadReport {
        if (event.kind != .added and event.kind != .modified and event.kind != .loaded_with_dependencies) return .{};
        const shader = service.getTyped(ShaderAsset, event.handle) orelse return .{};
        return self.updateSource(shader.uri, shader.source, validator, context);
    }

    /// Recompose affected roots. Failed composition or validation preserves the previous revision.
    pub fn updateSource(self: *ShaderReloadCache, uri: []const u8, source: []const u8, validator: ?Validator, context: ?*anyopaque) !ShaderReloadReport {
        const changed = if (self.library.get(uri)) |old| !std.mem.eql(u8, old, source) else true;
        if (changed) try self.library.register(uri, source);
        var report = ShaderReloadReport{};
        for (self.shaders.items, 0..) |*shader, index| {
            var affected = std.mem.eql(u8, shader.root, uri);
            for (shader.composed.dependencies) |dep| {
                if (std.mem.eql(u8, dep, uri)) affected = true;
            }
            if (!affected or (!changed and !shader.dirty)) continue;
            var candidate = composeWithFeatures(self.allocator, shader.root, self.library.asResolver(), .{ .flags = shader.flags }) catch {
                shader.dirty = true;
                report.failed += 1;
                continue;
            };
            if (validator) |validate| {
                if (!validate(context, index, &candidate)) {
                    candidate.deinit();
                    shader.dirty = true;
                    report.failed += 1;
                    continue;
                }
            }
            shader.composed.deinit();
            shader.composed = candidate;
            shader.dirty = false;
            shader.revision += 1;
            report.updated += 1;
        }
        return report;
    }
};

/// Structured diagnostic emitted when shader composition or GPU compilation fails.
pub const ShaderCompileDiagnostic = struct {
    stage: enum { compose, vertex, fragment, pipeline },
    uri: []const u8,
    line: u32 = 0,
    message: []const u8,
};

/// Translates a WGSL compiler error line against `composed.mapLine` into a `ShaderCompileDiagnostic`.
pub fn mapDiagnostic(
    composed: ?*const ComposedShader,
    fallback_uri: []const u8,
    stage: @TypeOf(@as(ShaderCompileDiagnostic, undefined).stage),
    wgsl_line: u32,
    message: []const u8,
) ShaderCompileDiagnostic {
    if (composed) |c| {
        if (c.mapLine(wgsl_line)) |loc| {
            return .{ .stage = stage, .uri = loc.uri, .line = loc.line, .message = message };
        }
    }
    return .{ .stage = stage, .uri = fallback_uri, .line = wgsl_line, .message = message };
}

/// Retires replaced GPU resources only once the submission serial they were last used in completes.
pub fn SubmissionRetirementQueue(comptime T: type) type {
    return struct {
        const Entry = struct {
            item: T,
            last_used_serial: u64,
        };

        allocator: std.mem.Allocator,
        pending: std.ArrayListUnmanaged(Entry) = .empty,

        pub fn init(allocator: std.mem.Allocator) @This() {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *@This(), destroy_fn: *const fn (T) void) void {
            for (self.pending.items) |e| destroy_fn(e.item);
            self.pending.deinit(self.allocator);
        }

        /// Enqueues `item` for destruction after `last_used_serial` finishes on the GPU.
        pub fn retire(self: *@This(), item: T, last_used_serial: u64) !void {
            try self.pending.append(self.allocator, .{ .item = item, .last_used_serial = last_used_serial });
        }

        /// Destroys all entries whose `last_used_serial <= completed_serial`.
        pub fn collect(self: *@This(), completed_serial: u64, destroy_fn: *const fn (T) void) void {
            var i: usize = 0;
            while (i < self.pending.items.len) {
                if (self.pending.items[i].last_used_serial <= completed_serial) {
                    const item = self.pending.items[i].item;
                    _ = self.pending.swapRemove(i);
                    destroy_fn(item);
                } else {
                    i += 1;
                }
            }
        }
    };
}

test "WESL compose handles zengy:: and super:: imports, @if conditionals, diamond dedup, and cycles" {
    var lib = ShaderLibrary.init(std.testing.allocator);
    defer lib.deinit();

    try lib.register("zengy://core/time.wesl", "struct Time { elapsed: f32, }\n");
    try lib.register("game://common/shared.wesl", "import zengy::core::time;\nfn shared_fn() -> f32 { return 1.0; }\n");
    try lib.register("game://shaders/a.wesl", "import super::common::shared;\nfn a() -> f32 { return shared_fn(); }\n");
    try lib.register("game://shaders/b.wesl", "import super::common::shared;\nfn b() -> f32 { return shared_fn(); }\n");
    try lib.register("game://shaders/root.wesl",
        \\import super::shaders::a;
        \\import super::shaders::b;
        \\@if(SKINNED)
        \\fn skin_offset() -> f32 { return 2.0; }
        \\@if(!SKINNED && SHADOW_PASS)
        \\fn static_shadow() -> f32 { return 0.0; }
        \\fn main() {}
        \\
    );

    // 1. With SKINNED enabled:
    var composed = try composeWithFeatures(
        std.testing.allocator,
        "game://shaders/root.wesl",
        lib.asResolver(),
        .{ .flags = &.{"SKINNED"} },
    );
    defer composed.deinit();

    try std.testing.expect(std.mem.count(u8, composed.source, "struct Time") == 1);
    try std.testing.expect(std.mem.count(u8, composed.source, "fn shared_fn()") == 1);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn skin_offset()") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn static_shadow()") == null);

    const m1 = composed.mapLine(1).?;
    try std.testing.expectEqualStrings("zengy://core/time.wesl", m1.uri);
    try std.testing.expectEqual(@as(u32, 1), m1.line);

    // 2. Cycle detection:
    try lib.register("game://cyc_a.wesl", "import cyc_b;\n");
    try lib.register("game://cyc_b.wesl", "import cyc_a;\n");
    try std.testing.expectError(error.ShaderImportCycle, compose(std.testing.allocator, "game://cyc_a.wesl", lib.asResolver()));

    // 3. Diagnostic line mapping & submission-serial retirement:
    const diag = mapDiagnostic(&composed, "fallback.wesl", .fragment, 1, "type mismatch");
    try std.testing.expectEqualStrings("zengy://core/time.wesl", diag.uri);
    try std.testing.expectEqual(@as(u32, 1), diag.line);

    const Counter = struct {
        var destroyed: usize = 0;
        fn destroy(v: u64) void {
            _ = v;
            destroyed += 1;
        }
    };
    var rq = SubmissionRetirementQueue(u64).init(std.testing.allocator);
    defer rq.deinit(Counter.destroy);
    try rq.retire(10, 5);
    try rq.retire(20, 8);
    rq.collect(4, Counter.destroy);
    try std.testing.expectEqual(@as(usize, 0), Counter.destroyed);
    rq.collect(5, Counter.destroy);
    try std.testing.expectEqual(@as(usize, 1), Counter.destroyed);
    rq.collect(8, Counter.destroy);
    try std.testing.expectEqual(@as(usize, 2), Counter.destroyed);

    // 4. Nested parentheses in @if(...) expressions:
    try std.testing.expect(evalFeatureExpr("A && (B || C)", .{ .flags = &.{ "A", "C" } }));
    try std.testing.expect(!evalFeatureExpr("A && (B || C)", .{ .flags = &.{"A"} }));
    try std.testing.expect(evalFeatureExpr("!(A && B) || C", .{ .flags = &.{"A"} }));
}

test "WESL linker handles allocation failures without leaking" {
    const OomTest = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var lib = ShaderLibrary.init(allocator);
            defer lib.deinit();
            try lib.register("zengy://core/time.wesl", "struct Time { t: f32, }\n");
            try lib.register("game://root.wesl", "import zengy::core::time;\n@if(A && (B || C))\nfn f() -> f32 { return 1.0; }\n");
            var comp = try composeWithFeatures(allocator, "game://root.wesl", lib.asResolver(), .{ .flags = &.{ "A", "C" } });
            comp.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, OomTest.run, .{});
}

test "conditional declarations ignore comment delimiters and map inline lines" {
    var library = ShaderLibrary.init(std.testing.allocator);
    defer library.deinit();
    try library.register("game://test.wesl", "@if(OFF)\nfn hidden() {\n// }\n/* { /* } */ } */\nlet x = 1;\n}\n@if(ON) fn visible() {}\nfn next() {}\n");
    var composed = try composeWithFeatures(std.testing.allocator, "game://test.wesl", library.asResolver(), .{ .flags = &.{"ON"} });
    defer composed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "hidden") == null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "let x") == null);
    try std.testing.expectEqual(@as(u32, 7), composed.mapLine(1).?.line);
    try std.testing.expectEqual(@as(u32, 8), composed.mapLine(2).?.line);
}

test "shader source updates recompose transitive dependents and preserve rejected revisions" {
    const Validator = struct {
        fn reject(_: ?*anyopaque, _: usize, _: *const ComposedShader) bool {
            return false;
        }
    };
    var cache = ShaderReloadCache.init(std.testing.allocator);
    defer cache.deinit();
    _ = try cache.updateSource("game://common.wesl", "fn shared() {}\n", null, null);
    _ = try cache.updateSource("game://middle.wesl", "#import \"game://common.wesl\"\n", null, null);
    _ = try cache.updateSource("game://root.wesl", "#import \"game://middle.wesl\"\nfn root() {}\n", null, null);
    const index = try cache.add("game://root.wesl", .{});
    const rejected = try cache.updateSource("game://common.wesl", "fn changed() {}\n", Validator.reject, null);
    try std.testing.expectEqual(@as(usize, 1), rejected.failed);
    try std.testing.expectEqual(@as(u64, 1), cache.shaders.items[index].revision);
    const accepted = try cache.updateSource("game://common.wesl", "fn changed_again() {}\n", null, null);
    try std.testing.expectEqual(@as(usize, 1), accepted.updated);
    try std.testing.expectEqual(@as(u64, 2), cache.shaders.items[index].revision);
    try std.testing.expect(std.mem.indexOf(u8, cache.shaders.items[index].composed.source, "changed_again") != null);
}
