//! Shader assets, `.wesl`/`.wgsl` loaders, and CPU-side WESL → WGSL linker.
//!
//! Supports WESL modular imports (`import zengy::pbr::surface;`,
//! `import super::common::noise;`, `import path::{a, b as c};`,
//! `import path as ns;`), conditional compilation (`@if(FLAG)`, `@if(!FLAG)`,
//! `&&`, `||`, typed constant comparisons), specialization constant
//! injection (`const`/`override`), and legacy `#import "URI"` directives.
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

/// Typed specialization constant value for WESL `@if(...)` evaluation and WGSL `const`/`override` injection.
pub const ShaderConstValue = union(enum) {
    bool_val: bool,
    i32_val: i32,
    u32_val: u32,
    f32_val: f32,

    /// Formats the constant as a WGSL type name (`bool`, `i32`, `u32`, `f32`).
    pub fn wgslType(self: ShaderConstValue) []const u8 {
        return switch (self) {
            .bool_val => "bool",
            .i32_val => "i32",
            .u32_val => "u32",
            .f32_val => "f32",
        };
    }

    /// Formats the constant as a WGSL literal string.
    pub fn formatWgslLiteral(self: ShaderConstValue, buf: []u8) ![]const u8 {
        return switch (self) {
            .bool_val => |v| if (v) "true" else "false",
            .i32_val => |v| std.fmt.bufPrint(buf, "{d}i", .{v}),
            .u32_val => |v| std.fmt.bufPrint(buf, "{d}u", .{v}),
            .f32_val => |v| blk: {
                const s = try std.fmt.bufPrint(buf, "{d}", .{v});
                if (std.mem.indexOfScalar(u8, s, '.') == null and std.mem.indexOfScalar(u8, s, 'e') == null and std.mem.indexOfScalar(u8, s, 'E') == null) {
                    if (s.len + 2 <= buf.len) {
                        buf[s.len] = '.';
                        buf[s.len + 1] = '0';
                        break :blk buf[0 .. s.len + 2];
                    }
                }
                break :blk s;
            },
        };
    }
};

/// Named specialization constant entry for `ShaderFeatureSet`.
pub const ShaderConstEntry = struct {
    name: []const u8,
    value: ShaderConstValue,
};

/// Dynamic map of named typed specialization constants (`ShaderConstValue`).
pub const ShaderConstMap = struct {
    allocator: std.mem.Allocator,
    entries: std.StringHashMapUnmanaged(ShaderConstValue) = .empty,

    /// Initializes an empty `ShaderConstMap`.
    pub fn init(allocator: std.mem.Allocator) ShaderConstMap {
        return .{ .allocator = allocator };
    }

    /// Frees all owned keys and map storage.
    pub fn deinit(self: *ShaderConstMap) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.entries.deinit(self.allocator);
    }

    /// Inserts or replaces a specialization constant `name` with `value`.
    pub fn put(self: *ShaderConstMap, name: []const u8, value: ShaderConstValue) !void {
        if (self.entries.getEntry(name)) |existing| {
            existing.value_ptr.* = value;
            return;
        }
        const copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(copy);
        try self.entries.put(self.allocator, copy, value);
    }

    /// Looks up a specialization constant by `name`.
    pub fn get(self: *const ShaderConstMap, name: []const u8) ?ShaderConstValue {
        return self.entries.get(name);
    }

    /// Materializes the map into an owned slice of `ShaderConstEntry`.
    pub fn toOwnedEntries(self: *const ShaderConstMap, allocator: std.mem.Allocator) ![]ShaderConstEntry {
        var list: std.ArrayList(ShaderConstEntry) = .empty;
        errdefer list.deinit(allocator);
        var it = self.entries.iterator();
        while (it.next()) |e| {
            try list.append(allocator, .{ .name = e.key_ptr.*, .value = e.value_ptr.* });
        }
        return list.toOwnedSlice(allocator);
    }
};

/// Set of active feature flags and typed specialization constants used to evaluate WESL `@if(...)` directives.
pub const ShaderFeatureSet = struct {
    flags: []const []const u8 = &.{},
    constants: []const ShaderConstEntry = &.{},

    /// Returns true if `name` is present in `flags`, or is a truthy specialization constant.
    pub fn has(self: ShaderFeatureSet, name: []const u8) bool {
        for (self.flags) |f| {
            if (std.mem.eql(u8, f, name)) return true;
        }
        if (self.getConst(name)) |val| {
            return switch (val) {
                .bool_val => |b| b,
                .i32_val => |v| v != 0,
                .u32_val => |v| v != 0,
                .f32_val => |v| v != 0.0,
            };
        }
        return false;
    }

    /// Looks up a typed specialization constant by `name`.
    pub fn getConst(self: ShaderFeatureSet, name: []const u8) ?ShaderConstValue {
        for (self.constants) |c| {
            if (std.mem.eql(u8, c.name, name)) return c.value;
        }
        return null;
    }

    fn getConstEntry(self: ShaderFeatureSet, name: []const u8) ?ShaderConstEntry {
        for (self.constants) |c| {
            if (std.mem.eql(u8, c.name, name)) return c;
        }
        return null;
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

    /// Removes a shader module under `uri`, returning `true` if an entry existed.
    pub fn remove(self: *ShaderLibrary, uri: []const u8) bool {
        if (self.entries.fetchRemove(uri)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value);
            return true;
        }
        return false;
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

/// A single item inside a selective WESL import (`import path::{Foo, Bar as Baz};`).
pub const ImportItem = struct {
    name: []const u8,
    alias: ?[]const u8 = null,
};

/// Classification of a parsed WESL or legacy `#import` statement.
pub const ImportKind = enum {
    legacy_hash_import,
    module_import,
    namespace_alias,
    selective,
};

/// Structured representation of a parsed WESL/`#import` directive.
pub const ParsedImport = struct {
    allocator: std.mem.Allocator,
    uri: []u8,
    kind: ImportKind,
    namespace_alias: ?[]const u8 = null,
    items: []ImportItem = &.{},

    /// Frees owned URI and selective item slice.
    pub fn deinit(self: *ParsedImport) void {
        self.allocator.free(self.uri);
        if (self.items.len > 0) {
            self.allocator.free(self.items);
        }
    }
};

/// Parses `#import "URI"` or WESL `import ...;` into a structured `ParsedImport`.
/// Supports:
/// - `#import "URI"`
/// - `import path::module;`
/// - `import path::module as ns;`
/// - `import path::module::{Foo, Bar as Baz};`
pub fn parseImportDirective(allocator: std.mem.Allocator, importer_uri: []const u8, line: []const u8) !?ParsedImport {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, trimmed, "#import")) {
        const rest = std.mem.trimStart(u8, trimmed["#import".len..], " \t");
        if (rest.len < 2 or rest[0] != '"') return null;
        const end_quote = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
        const uri = rest[1..end_quote];
        const trailing = std.mem.trim(u8, rest[end_quote + 1 ..], " \t");
        if (trailing.len > 0 and !std.mem.startsWith(u8, trailing, "//")) return null;
        return .{
            .allocator = allocator,
            .uri = try resolveImportUri(allocator, importer_uri, uri),
            .kind = .legacy_hash_import,
        };
    }
    if (std.mem.startsWith(u8, trimmed, "import ") or std.mem.startsWith(u8, trimmed, "import\t")) {
        var rest = std.mem.trimStart(u8, trimmed["import".len..], " \t");
        if (std.mem.indexOf(u8, rest, "//")) |cmt| {
            rest = std.mem.trimEnd(u8, rest[0..cmt], " \t");
        }
        rest = std.mem.trimEnd(u8, rest, " \t;");
        if (rest.len == 0) return null;

        if (std.mem.indexOf(u8, rest, "::{")) |brace_start| {
            const mod_part = std.mem.trim(u8, rest[0..brace_start], " \t");
            const close_brace = std.mem.lastIndexOfScalar(u8, rest, '}') orelse return error.ShaderSyntaxError;
            const inner = rest[brace_start + 3 .. close_brace];
            var items_list: std.ArrayList(ImportItem) = .empty;
            errdefer items_list.deinit(allocator);

            var it = std.mem.splitScalar(u8, inner, ',');
            while (it.next()) |raw_item| {
                const item_str = std.mem.trim(u8, raw_item, " \t");
                if (item_str.len == 0) continue;
                if (std.mem.indexOf(u8, item_str, " as ")) |as_idx| {
                    const sym = std.mem.trim(u8, item_str[0..as_idx], " \t");
                    const alias_name = std.mem.trim(u8, item_str[as_idx + 4 ..], " \t");
                    if (sym.len == 0 or alias_name.len == 0) return error.ShaderSyntaxError;
                    try items_list.append(allocator, .{ .name = sym, .alias = alias_name });
                } else {
                    try items_list.append(allocator, .{ .name = item_str, .alias = null });
                }
            }
            const uri = try weslPathToUri(allocator, importer_uri, mod_part);
            errdefer allocator.free(uri);
            return .{
                .allocator = allocator,
                .uri = uri,
                .kind = .selective,
                .items = try items_list.toOwnedSlice(allocator),
            };
        }

        if (std.mem.indexOf(u8, rest, " as ")) |as_idx| {
            const mod_part = std.mem.trim(u8, rest[0..as_idx], " \t");
            const ns = std.mem.trim(u8, rest[as_idx + 4 ..], " \t");
            if (mod_part.len == 0 or ns.len == 0) return error.ShaderSyntaxError;
            return .{
                .allocator = allocator,
                .uri = try weslPathToUri(allocator, importer_uri, mod_part),
                .kind = .namespace_alias,
                .namespace_alias = ns,
            };
        }

        const default_ns = if (std.mem.lastIndexOf(u8, rest, "::")) |sep|
            std.mem.trim(u8, rest[sep + 2 ..], " \t")
        else
            std.mem.trim(u8, rest, " \t");

        return .{
            .allocator = allocator,
            .uri = try weslPathToUri(allocator, importer_uri, rest),
            .kind = .module_import,
            .namespace_alias = if (default_ns.len > 0) default_ns else null,
        };
    }
    return null;
}

/// Parses `#import "URI"` or WESL `import path::...;` if `line` is an import statement.
pub fn parseImportLine(allocator: std.mem.Allocator, importer_uri: []const u8, line: []const u8) !?[]u8 {
    const parsed = (try parseImportDirective(allocator, importer_uri, line)) orelse return null;
    if (parsed.items.len > 0) allocator.free(parsed.items);
    return parsed.uri;
}

const EvalAtom = union(enum) {
    bool_v: bool,
    int_v: i64,
    uint_v: u64,
    float_v: f64,
};

fn resolveEvalAtom(token_raw: []const u8, features: ShaderFeatureSet) ?EvalAtom {
    const token = std.mem.trim(u8, token_raw, " \t");
    if (token.len == 0) return null;
    if (std.mem.eql(u8, token, "true")) return .{ .bool_v = true };
    if (std.mem.eql(u8, token, "false")) return .{ .bool_v = false };

    if (features.getConst(token)) |cv| {
        return switch (cv) {
            .bool_val => |b| .{ .bool_v = b },
            .i32_val => |v| .{ .int_v = v },
            .u32_val => |v| .{ .uint_v = v },
            .f32_val => |v| .{ .float_v = v },
        };
    }

    if (std.mem.endsWith(u8, token, "u") and token.len > 1) {
        if (std.fmt.parseInt(u64, token[0 .. token.len - 1], 0)) |v| return .{ .uint_v = v } else |_| {}
    }
    if (std.mem.endsWith(u8, token, "i") and token.len > 1) {
        if (std.fmt.parseInt(i64, token[0 .. token.len - 1], 0)) |v| return .{ .int_v = v } else |_| {}
    }
    if (std.mem.endsWith(u8, token, "f") and token.len > 1) {
        if (std.fmt.parseFloat(f64, token[0 .. token.len - 1])) |v| return .{ .float_v = v } else |_| {}
    }
    if (std.mem.indexOfAny(u8, token, ".eE") != null) {
        if (std.fmt.parseFloat(f64, token)) |v| return .{ .float_v = v } else |_| {}
    }
    if (std.fmt.parseInt(i64, token, 0)) |v| return .{ .int_v = v } else |_| {}

    return .{ .bool_v = features.has(token) };
}

fn atomAsFloat(a: EvalAtom) ?f64 {
    return switch (a) {
        .int_v => |v| @floatFromInt(v),
        .uint_v => |v| @floatFromInt(v),
        .float_v => |v| v,
        .bool_v => null,
    };
}

fn compareEvalAtoms(lhs: EvalAtom, op: []const u8, rhs: EvalAtom) bool {
    if (std.mem.eql(u8, op, "==") or std.mem.eql(u8, op, "!=")) {
        const eq = switch (lhs) {
            .bool_v => |lb| switch (rhs) {
                .bool_v => |rb| lb == rb,
                else => false,
            },
            .int_v, .uint_v, .float_v => blk: {
                const lf = atomAsFloat(lhs) orelse break :blk false;
                const rf = atomAsFloat(rhs) orelse break :blk false;
                break :blk lf == rf;
            },
        };
        return if (std.mem.eql(u8, op, "==")) eq else !eq;
    }
    const lf = atomAsFloat(lhs) orelse return false;
    const rf = atomAsFloat(rhs) orelse return false;
    if (std.mem.eql(u8, op, ">=")) return lf >= rf;
    if (std.mem.eql(u8, op, "<=")) return lf <= rf;
    if (std.mem.eql(u8, op, ">")) return lf > rf;
    if (std.mem.eql(u8, op, "<")) return lf < rf;
    return false;
}

/// Evaluates a WESL `@if(EXPR)` boolean expression against `features`.
/// Supports `!FLAG`, nested parentheses `(A || B) && C`, `&&`, `||`,
/// and typed constant comparisons (`==`, `!=`, `>=`, `<=`, `>`, `<`).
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

    // Check top-level comparison operators (`==`, `!=`, `>=`, `<=`, `>`, `<`).
    const ops = [_][]const u8{ "==", "!=", ">=", "<=", ">", "<" };
    depth = 0;
    i = 0;
    while (i < trimmed.len) : (i += 1) {
        if (trimmed[i] == '(') {
            depth += 1;
            continue;
        } else if (trimmed[i] == ')') {
            depth -= 1;
            continue;
        }
        if (depth == 0) {
            for (ops) |op| {
                if (i + op.len <= trimmed.len and std.mem.eql(u8, trimmed[i .. i + op.len], op)) {
                    const lhs = resolveEvalAtom(trimmed[0..i], features) orelse return false;
                    const rhs = resolveEvalAtom(trimmed[i + op.len ..], features) orelse return false;
                    return compareEvalAtoms(lhs, op, rhs);
                }
            }
        }
    }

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
    return composeWithDiagnostics(allocator, root_uri, resolver, features, null);
}

/// Links `root_uri` and all transitive WESL/`#import` dependencies into standard WGSL,
/// recording a `ShaderCompileDiagnostic` (with `uri` and `line`) in `out_diagnostic` on failure.
/// Caller owns `out_diagnostic.uri` and `out_diagnostic.message` if populated (allocated via `allocator`).
pub fn composeWithDiagnostics(
    allocator: std.mem.Allocator,
    root_uri: []const u8,
    resolver: SourceResolver,
    features: ShaderFeatureSet,
    out_diagnostic: ?*?ShaderCompileDiagnostic,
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

    var overridden_consts = std.StringHashMap(void).init(allocator);
    defer overridden_consts.deinit();

    var composed_line: u32 = 1;
    var diag_state: ComposeDiagnosticState = .{ .allocator = allocator };
    errdefer diag_state.deinit();

    composeRecursive(
        allocator,
        root_uri,
        resolver,
        features,
        &out_src,
        &line_map,
        &deps,
        &visited,
        &active,
        &overridden_consts,
        &composed_line,
        true,
        &diag_state,
    ) catch |err| {
        if (out_diagnostic) |slot| {
            if (diag_state.uri != null) {
                slot.* = .{
                    .stage = .compose,
                    .uri = diag_state.uri.?,
                    .line = diag_state.line,
                    .message = diag_state.message orelse try allocator.dupe(u8, @errorName(err)),
                };
                diag_state.uri = null;
                diag_state.message = null;
            }
        }
        return err;
    };
    diag_state.deinit();

    // Inject typed specialization constants not already declared as `override` in-place.
    if (features.constants.len > 0) {
        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(allocator);
        var header_lines: u32 = 0;
        var lit_buf: [64]u8 = undefined;

        for (features.constants) |c| {
            if (overridden_consts.contains(c.name)) continue;
            const lit = try c.value.formatWgslLiteral(&lit_buf);
            try header.appendSlice(allocator, "const ");
            try header.appendSlice(allocator, c.name);
            try header.appendSlice(allocator, ": ");
            try header.appendSlice(allocator, c.value.wgslType());
            try header.appendSlice(allocator, " = ");
            try header.appendSlice(allocator, lit);
            try header.appendSlice(allocator, ";\n");
            header_lines += 1;
        }

        if (header_lines > 0) {
            for (line_map.items) |*m| {
                m.composed_start_line += header_lines;
            }
            const body = try out_src.toOwnedSlice(allocator);
            defer allocator.free(body);
            try out_src.appendSlice(allocator, header.items);
            try out_src.appendSlice(allocator, body);
        }
    }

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

const ComposeDiagnosticState = struct {
    allocator: std.mem.Allocator,
    uri: ?[]u8 = null,
    line: u32 = 0,
    message: ?[]u8 = null,

    fn deinit(self: *ComposeDiagnosticState) void {
        if (self.uri) |u| self.allocator.free(u);
        if (self.message) |m| self.allocator.free(m);
        self.uri = null;
        self.message = null;
    }

    fn set(self: *ComposeDiagnosticState, uri: []const u8, line: u32, msg: []const u8) void {
        if (self.uri != null) return;
        self.uri = self.allocator.dupe(u8, uri) catch null;
        self.line = line;
        self.message = self.allocator.dupe(u8, msg) catch null;
    }
};

const SymbolKind = enum {
    function,
    type_decl,
    const_decl,
    var_decl,
};

const DeclaredSymbol = struct {
    name: []const u8,
    kind: SymbolKind,
};

fn isIdentChar(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
}

fn isIdentStart(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '_';
}

fn readIdent(s: []const u8, start: usize) []const u8 {
    var i = start;
    while (i < s.len and isIdentChar(s[i])) : (i += 1) {}
    return s[start..i];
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

fn collectDeclaredSymbols(allocator: std.mem.Allocator, src: []const u8, out: *std.ArrayList(DeclaredSymbol)) !void {
    var depth: i32 = 0;
    var block_depth: usize = 0;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw_line| {
        const line_no_cr = std.mem.trimEnd(u8, raw_line, "\r");
        const line = if (std.mem.indexOf(u8, line_no_cr, "//")) |c|
            std.mem.trim(u8, line_no_cr[0..c], " \t")
        else
            std.mem.trim(u8, line_no_cr, " \t");

        if (depth == 0 and block_depth == 0 and line.len > 0) {
            if (std.mem.startsWith(u8, line, "fn ") or std.mem.startsWith(u8, line, "fn\t")) {
                const rest = std.mem.trimStart(u8, line[2..], " \t");
                const name = readIdent(rest, 0);
                if (name.len > 0) try out.append(allocator, .{ .name = name, .kind = .function });
            } else if (std.mem.startsWith(u8, line, "struct ") or std.mem.startsWith(u8, line, "struct\t")) {
                const rest = std.mem.trimStart(u8, line[6..], " \t");
                const name = readIdent(rest, 0);
                if (name.len > 0) try out.append(allocator, .{ .name = name, .kind = .type_decl });
            } else if (std.mem.startsWith(u8, line, "alias ") or std.mem.startsWith(u8, line, "alias\t")) {
                const rest = std.mem.trimStart(u8, line[5..], " \t");
                const name = readIdent(rest, 0);
                if (name.len > 0) try out.append(allocator, .{ .name = name, .kind = .type_decl });
            } else if (std.mem.startsWith(u8, line, "const ") or std.mem.startsWith(u8, line, "const\t")) {
                const rest = std.mem.trimStart(u8, line[5..], " \t");
                const name = readIdent(rest, 0);
                if (name.len > 0) try out.append(allocator, .{ .name = name, .kind = .const_decl });
            } else if (std.mem.startsWith(u8, line, "override ") or std.mem.startsWith(u8, line, "override\t")) {
                const rest = std.mem.trimStart(u8, line[8..], " \t");
                const name = readIdent(rest, 0);
                if (name.len > 0) try out.append(allocator, .{ .name = name, .kind = .const_decl });
            } else if (std.mem.startsWith(u8, line, "var")) {
                var rest = line[3..];
                if (rest.len > 0 and rest[0] == '<') {
                    if (std.mem.indexOfScalar(u8, rest, '>')) |gt| {
                        rest = rest[gt + 1 ..];
                    }
                }
                if (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t' or rest[0] == '<')) {
                    const trimmed_rest = std.mem.trimStart(u8, rest, " \t");
                    const name = readIdent(trimmed_rest, 0);
                    if (name.len > 0) try out.append(allocator, .{ .name = name, .kind = .var_decl });
                }
            }
        }
        var b = Delimiters{ .block_depth = block_depth };
        b.scan(line_no_cr);
        block_depth = b.block_depth;
        depth += b.open - b.close;
        if (depth < 0) depth = 0;
    }
}

fn findDeclaredSymbol(syms: []const DeclaredSymbol, name: []const u8) ?DeclaredSymbol {
    for (syms) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

const ImportedSymbolBinding = struct {
    source_uri: []u8,
    original_name: []u8,
    kind: SymbolKind,
};

const SymbolAliasRewrite = struct {
    alias_name: []const u8,
    target_name: []const u8,
};

fn rewriteLineIdentifiersAndNamespaces(
    allocator: std.mem.Allocator,
    line: []const u8,
    namespaces: *const std.StringHashMap([]const u8),
    fn_rewrites: []const SymbolAliasRewrite,
    out: *std.ArrayList(u8),
) !void {
    if (namespaces.count() == 0 and fn_rewrites.len == 0) {
        try out.appendSlice(allocator, line);
        return;
    }

    var i: usize = 0;
    while (i < line.len) {
        if (isIdentStart(line[i])) {
            const ident = readIdent(line, i);
            const after = i + ident.len;
            if (after + 2 <= line.len and line[after] == ':' and line[after + 1] == ':') {
                if (namespaces.contains(ident)) {
                    const sym_start = after + 2;
                    if (sym_start < line.len and isIdentStart(line[sym_start])) {
                        const sym = readIdent(line, sym_start);
                        try out.appendSlice(allocator, sym);
                        i = sym_start + sym.len;
                        continue;
                    }
                }
            }
            const preceded_by_dot_or_colon = i > 0 and (line[i - 1] == '.' or line[i - 1] == ':');
            if (!preceded_by_dot_or_colon) {
                var replaced = false;
                for (fn_rewrites) |rw| {
                    if (std.mem.eql(u8, ident, rw.alias_name)) {
                        try out.appendSlice(allocator, rw.target_name);
                        i = after;
                        replaced = true;
                        break;
                    }
                }
                if (replaced) continue;
            }
            try out.appendSlice(allocator, ident);
            i = after;
        } else {
            try out.append(allocator, line[i]);
            i += 1;
        }
    }
}

fn tryRewriteOverrideLine(
    allocator: std.mem.Allocator,
    line: []const u8,
    features: ShaderFeatureSet,
    overridden_consts: *std.StringHashMap(void),
    out_src: *std.ArrayList(u8),
) !bool {
    if (features.constants.len == 0) return false;
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, "override ") and !std.mem.startsWith(u8, trimmed, "override\t")) return false;
    const after_kw = std.mem.trimStart(u8, trimmed["override".len..], " \t");
    const name = readIdent(after_kw, 0);
    if (name.len == 0) return false;
    const entry = features.getConstEntry(name) orelse return false;

    var lit_buf: [64]u8 = undefined;
    const lit = try entry.value.formatWgslLiteral(&lit_buf);

    try out_src.appendSlice(allocator, "const ");
    try out_src.appendSlice(allocator, entry.name);
    try out_src.appendSlice(allocator, ": ");
    try out_src.appendSlice(allocator, entry.value.wgslType());
    try out_src.appendSlice(allocator, " = ");
    try out_src.appendSlice(allocator, lit);
    try out_src.appendSlice(allocator, ";\n");

    if (!overridden_consts.contains(entry.name)) {
        try overridden_consts.put(entry.name, {});
    }
    return true;
}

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
    overridden_consts: *std.StringHashMap(void),
    composed_line: *u32,
    is_root: bool,
    diag_state: *ComposeDiagnosticState,
) anyerror!void {
    if (active.contains(uri)) {
        diag_state.set(uri, 1, "circular shader import detected");
        return error.ShaderImportCycle;
    }
    if (visited.contains(uri)) return;

    const src = resolver.resolve(uri) orelse {
        diag_state.set(uri, 1, "imported shader module not found");
        return error.ShaderImportNotFound;
    };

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

    var namespaces = std.StringHashMap([]const u8).init(allocator);
    defer {
        var ns_it = namespaces.keyIterator();
        while (ns_it.next()) |k| allocator.free(k.*);
        namespaces.deinit();
    }

    var imported_symbols = std.StringHashMap(ImportedSymbolBinding).init(allocator);
    defer {
        var sym_it = imported_symbols.iterator();
        while (sym_it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.source_uri);
            allocator.free(e.value_ptr.original_name);
        }
        imported_symbols.deinit();
    }

    var fn_rewrites: std.ArrayList(SymbolAliasRewrite) = .empty;
    defer {
        for (fn_rewrites.items) |rw| {
            allocator.free(rw.alias_name);
            allocator.free(rw.target_name);
        }
        fn_rewrites.deinit(allocator);
    }

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);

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

        const maybe_import = parseImportDirective(allocator, uri, line) catch |err| {
            diag_state.set(uri, src_line, "invalid import syntax");
            return err;
        };
        if (maybe_import) |parsed_val| {
            var parsed = parsed_val;
            defer parsed.deinit();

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

            composeRecursive(
                allocator,
                parsed.uri,
                resolver,
                features,
                out_src,
                line_map,
                deps,
                visited,
                active,
                overridden_consts,
                composed_line,
                false,
                diag_state,
            ) catch |err| {
                // The missing module records its own URI first. The import line in the requesting
                // file is the origin the caller needs in order to fix the source.
                if (diag_state.uri) |previous| diag_state.allocator.free(previous);
                if (diag_state.message) |previous| diag_state.allocator.free(previous);
                diag_state.uri = null;
                diag_state.message = null;
                if (err == error.ShaderImportNotFound) {
                    diag_state.set(uri, src_line, "imported shader module not found");
                } else {
                    diag_state.set(uri, src_line, @errorName(err));
                }
                return err;
            };

            if (parsed.namespace_alias) |ns| {
                if (!namespaces.contains(ns)) {
                    const ns_copy = try allocator.dupe(u8, ns);
                    errdefer allocator.free(ns_copy);
                    try namespaces.put(ns_copy, "");
                }
            }

            if (resolver.resolve(parsed.uri)) |dep_src| {
                var dep_syms: std.ArrayList(DeclaredSymbol) = .empty;
                defer dep_syms.deinit(allocator);
                try collectDeclaredSymbols(allocator, dep_src, &dep_syms);

                switch (parsed.kind) {
                    .selective => {
                        for (parsed.items) |item| {
                            const sym = findDeclaredSymbol(dep_syms.items, item.name) orelse {
                                diag_state.set(uri, src_line, "selective import symbol not found in module");
                                return error.ShaderImportSymbolNotFound;
                            };
                            const local_name = item.alias orelse item.name;
                            if (imported_symbols.get(local_name)) |existing| {
                                if (!std.mem.eql(u8, existing.source_uri, parsed.uri) or
                                    !std.mem.eql(u8, existing.original_name, item.name))
                                {
                                    diag_state.set(uri, src_line, "unaliased symbol collision across imported modules");
                                    return error.ShaderSymbolCollision;
                                }
                            } else {
                                const k_copy = try allocator.dupe(u8, local_name);
                                errdefer allocator.free(k_copy);
                                const u_copy = try allocator.dupe(u8, parsed.uri);
                                errdefer allocator.free(u_copy);
                                const n_copy = try allocator.dupe(u8, item.name);
                                errdefer allocator.free(n_copy);
                                try imported_symbols.put(k_copy, .{
                                    .source_uri = u_copy,
                                    .original_name = n_copy,
                                    .kind = sym.kind,
                                });
                            }

                            if (item.alias) |alias_name| {
                                switch (sym.kind) {
                                    .type_decl => {
                                        const alias_start = composed_line.*;
                                        try out_src.appendSlice(allocator, "alias ");
                                        try out_src.appendSlice(allocator, alias_name);
                                        try out_src.appendSlice(allocator, " = ");
                                        try out_src.appendSlice(allocator, item.name);
                                        try out_src.appendSlice(allocator, ";\n");
                                        composed_line.* += 1;
                                        const map_uri = try allocator.dupe(u8, uri);
                                        errdefer allocator.free(map_uri);
                                        try line_map.append(allocator, .{
                                            .composed_start_line = alias_start,
                                            .line_count = 1,
                                            .source_uri = map_uri,
                                            .source_start_line = src_line,
                                        });
                                    },
                                    .const_decl => {
                                        const alias_start = composed_line.*;
                                        try out_src.appendSlice(allocator, "const ");
                                        try out_src.appendSlice(allocator, alias_name);
                                        try out_src.appendSlice(allocator, " = ");
                                        try out_src.appendSlice(allocator, item.name);
                                        try out_src.appendSlice(allocator, ";\n");
                                        composed_line.* += 1;
                                        const map_uri = try allocator.dupe(u8, uri);
                                        errdefer allocator.free(map_uri);
                                        try line_map.append(allocator, .{
                                            .composed_start_line = alias_start,
                                            .line_count = 1,
                                            .source_uri = map_uri,
                                            .source_start_line = src_line,
                                        });
                                    },
                                    .function, .var_decl => {
                                        const a_copy = try allocator.dupe(u8, alias_name);
                                        errdefer allocator.free(a_copy);
                                        const t_copy = try allocator.dupe(u8, item.name);
                                        errdefer allocator.free(t_copy);
                                        try fn_rewrites.append(allocator, .{
                                            .alias_name = a_copy,
                                            .target_name = t_copy,
                                        });
                                    },
                                }
                            }
                        }
                    },
                    .module_import, .legacy_hash_import => {
                        for (dep_syms.items) |sym| {
                            if (imported_symbols.get(sym.name)) |existing| {
                                if (!std.mem.eql(u8, existing.source_uri, parsed.uri)) {
                                    diag_state.set(uri, src_line, "unaliased symbol collision across imported modules");
                                    return error.ShaderSymbolCollision;
                                }
                            } else {
                                const k_copy = try allocator.dupe(u8, sym.name);
                                errdefer allocator.free(k_copy);
                                const u_copy = try allocator.dupe(u8, parsed.uri);
                                errdefer allocator.free(u_copy);
                                const n_copy = try allocator.dupe(u8, sym.name);
                                errdefer allocator.free(n_copy);
                                try imported_symbols.put(k_copy, .{
                                    .source_uri = u_copy,
                                    .original_name = n_copy,
                                    .kind = sym.kind,
                                });
                            }
                        }
                    },
                    .namespace_alias => {},
                }
            }

            chunk_start_composed = composed_line.*;
            chunk_start_src = src_line + 1;
        } else if (try tryRewriteOverrideLine(allocator, line, features, overridden_consts, out_src)) {
            composed_line.* += 1;
            chunk_lines += 1;
        } else {
            line_buf.clearRetainingCapacity();
            try rewriteLineIdentifiersAndNamespaces(allocator, line, &namespaces, fn_rewrites.items, &line_buf);
            try out_src.appendSlice(allocator, line_buf.items);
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
    constants: []const ShaderConstEntry = &.{},
    composed: ComposedShader,
    revision: u64 = 1,
    dirty: bool = false,
    invalidated: bool = false,
};

/// Summary of a `ShaderReloadCache` update or removal pass.
pub const ShaderReloadReport = struct {
    updated: usize = 0,
    failed: usize = 0,
    invalidated: usize = 0,
};

/// Published shader update drained by `Render3DService` / `MaterialRegistry` to bump material revisions.
pub const PublishedShaderUpdate = struct {
    allocator: std.mem.Allocator,
    uri: []u8,
    revision: u64,
    source: []u8,

    /// Frees owned `uri` and `source` buffers.
    pub fn deinit(self: *PublishedShaderUpdate) void {
        self.allocator.free(self.uri);
        self.allocator.free(self.source);
    }
};

/// Frees a slice of `PublishedShaderUpdate` returned by `ShaderReloadCache.drainPublishedUpdates`.
pub fn freePublishedUpdates(allocator: std.mem.Allocator, updates: []PublishedShaderUpdate) void {
    for (updates) |*u| u.deinit();
    allocator.free(updates);
}

/// Owns shader sources and tracks transitive imports for incremental recomposition.
/// Route source changes through `updateSource` and removals through `removeSource`.
/// The optional validator can compile a candidate before publication. Its arguments are
/// borrowed only for the duration of the call.
pub const ShaderReloadCache = struct {
    allocator: std.mem.Allocator,
    library: ShaderLibrary,
    shaders: std.ArrayList(ReloadableShader) = .empty,
    pending_updates: std.ArrayListUnmanaged(PublishedShaderUpdate) = .empty,
    pub const Validator = *const fn (?*anyopaque, usize, *const ComposedShader) bool;

    /// Initializes an empty `ShaderReloadCache`.
    pub fn init(allocator: std.mem.Allocator) ShaderReloadCache {
        return .{ .allocator = allocator, .library = ShaderLibrary.init(allocator) };
    }

    /// Frees all cached shaders, feature flags/constants, pending updates, and source library entries.
    pub fn deinit(self: *ShaderReloadCache) void {
        for (self.shaders.items) |*shader| {
            shader.composed.deinit();
            self.allocator.free(shader.root);
            for (shader.flags) |flag| self.allocator.free(flag);
            self.allocator.free(shader.flags);
            for (shader.constants) |c| self.allocator.free(c.name);
            if (shader.constants.len > 0) self.allocator.free(shader.constants);
        }
        self.shaders.deinit(self.allocator);
        for (self.pending_updates.items) |*u| u.deinit();
        self.pending_updates.deinit(self.allocator);
        self.library.deinit();
    }

    /// Adds a root and copies its feature flags and constants. The returned index remains stable.
    pub fn add(self: *ShaderReloadCache, root: []const u8, features: ShaderFeatureSet) !usize {
        const root_copy = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(root_copy);

        const flags = try self.allocator.alloc([]const u8, features.flags.len);
        var copied_flags: usize = 0;
        errdefer {
            for (flags[0..copied_flags]) |flag| self.allocator.free(flag);
            self.allocator.free(flags);
        }
        for (features.flags, 0..) |flag, i| {
            flags[i] = try self.allocator.dupe(u8, flag);
            copied_flags += 1;
        }

        const constants: []ShaderConstEntry = if (features.constants.len > 0)
            try self.allocator.alloc(ShaderConstEntry, features.constants.len)
        else
            &.{};
        var copied_consts: usize = 0;
        errdefer {
            for (constants[0..copied_consts]) |c| self.allocator.free(c.name);
            if (constants.len > 0) self.allocator.free(constants);
        }
        for (features.constants, 0..) |c, i| {
            constants[i] = .{
                .name = try self.allocator.dupe(u8, c.name),
                .value = c.value,
            };
            copied_consts += 1;
        }

        var composed = try composeWithFeatures(
            self.allocator,
            root,
            self.library.asResolver(),
            .{ .flags = flags, .constants = constants },
        );
        errdefer composed.deinit();
        const index = self.shaders.items.len;
        try self.shaders.append(self.allocator, .{
            .root = root_copy,
            .flags = flags,
            .constants = constants,
            .composed = composed,
        });
        return index;
    }

    /// Feed an asset lifecycle event into the cache. Non-shader events are ignored.
    pub fn processAssetEvent(
        self: *ShaderReloadCache,
        service: *const assets.AssetService,
        event: assets.AssetEvent,
        validator: ?Validator,
        context: ?*anyopaque,
    ) !ShaderReloadReport {
        if (event.kind == .removed) {
            return self.removeSource(event.uri, validator, context);
        }
        if (event.kind != .added and event.kind != .modified and event.kind != .loaded_with_dependencies) return .{};
        const shader = service.getTyped(ShaderAsset, event.handle) orelse return .{};
        return self.updateSource(shader.uri, shader.source, validator, context);
    }

    /// Recompose affected roots. Failed composition or validation preserves the previous revision.
    pub fn updateSource(
        self: *ShaderReloadCache,
        uri: []const u8,
        source: []const u8,
        validator: ?Validator,
        context: ?*anyopaque,
    ) !ShaderReloadReport {
        const changed = if (self.library.get(uri)) |old| !std.mem.eql(u8, old, source) else true;
        if (changed) try self.library.register(uri, source);
        var report = ShaderReloadReport{};
        for (self.shaders.items, 0..) |*shader, index| {
            var affected = std.mem.eql(u8, shader.root, uri);
            for (shader.composed.dependencies) |dep| {
                if (std.mem.eql(u8, dep, uri)) affected = true;
            }
            if (!affected or (!changed and !shader.dirty)) continue;
            var candidate = composeWithFeatures(
                self.allocator,
                shader.root,
                self.library.asResolver(),
                .{ .flags = shader.flags, .constants = shader.constants },
            ) catch {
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
            const next_rev = shader.revision + 1;
            try self.enqueuePublishedUpdate(shader.root, next_rev, candidate.source);
            shader.composed.deinit();
            shader.composed = candidate;
            shader.dirty = false;
            shader.invalidated = false;
            shader.revision = next_rev;
            report.updated += 1;
        }
        return report;
    }

    /// Removes `uri` from the source library and invalidates or recomposes affected roots.
    pub fn removeSource(
        self: *ShaderReloadCache,
        uri: []const u8,
        validator: ?Validator,
        context: ?*anyopaque,
    ) !ShaderReloadReport {
        _ = self.library.remove(uri);
        var report = ShaderReloadReport{};
        for (self.shaders.items, 0..) |*shader, index| {
            const is_root = std.mem.eql(u8, shader.root, uri);
            var depends = false;
            for (shader.composed.dependencies) |dep| {
                if (std.mem.eql(u8, dep, uri)) {
                    depends = true;
                    break;
                }
            }
            if (!is_root and !depends) continue;
            if (is_root) {
                shader.dirty = true;
                shader.invalidated = true;
                report.invalidated += 1;
                continue;
            }
            var candidate = composeWithFeatures(
                self.allocator,
                shader.root,
                self.library.asResolver(),
                .{ .flags = shader.flags, .constants = shader.constants },
            ) catch {
                shader.dirty = true;
                shader.invalidated = true;
                report.failed += 1;
                report.invalidated += 1;
                continue;
            };
            if (validator) |validate| {
                if (!validate(context, index, &candidate)) {
                    candidate.deinit();
                    shader.dirty = true;
                    shader.invalidated = true;
                    report.failed += 1;
                    report.invalidated += 1;
                    continue;
                }
            }
            const next_rev = shader.revision + 1;
            self.enqueuePublishedUpdate(shader.root, next_rev, candidate.source) catch |err| {
                candidate.deinit();
                return err;
            };
            shader.composed.deinit();
            shader.composed = candidate;
            shader.dirty = false;
            shader.invalidated = false;
            shader.revision = next_rev;
            report.updated += 1;
        }
        return report;
    }

    /// Drains all newly published shader updates since the last drain.
    /// Caller owns the returned slice and must free it with `freePublishedUpdates`.
    pub fn drainPublishedUpdates(self: *ShaderReloadCache, allocator: std.mem.Allocator) ![]PublishedShaderUpdate {
        if (self.pending_updates.items.len == 0) return &.{};
        var out = try allocator.alloc(PublishedShaderUpdate, self.pending_updates.items.len);
        var copied: usize = 0;
        errdefer {
            for (out[0..copied]) |*u| u.deinit();
            allocator.free(out);
        }
        for (self.pending_updates.items, 0..) |u, i| {
            const uri_copy = try allocator.dupe(u8, u.uri);
            errdefer allocator.free(uri_copy);
            const src_copy = try allocator.dupe(u8, u.source);
            out[i] = .{
                .allocator = allocator,
                .uri = uri_copy,
                .revision = u.revision,
                .source = src_copy,
            };
            copied += 1;
        }
        for (self.pending_updates.items) |*u| u.deinit();
        self.pending_updates.clearRetainingCapacity();
        return out;
    }

    fn enqueuePublishedUpdate(self: *ShaderReloadCache, uri: []const u8, revision: u64, source: []const u8) !void {
        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const src_copy = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(src_copy);
        try self.pending_updates.append(self.allocator, .{
            .allocator = self.allocator,
            .uri = uri_copy,
            .revision = revision,
            .source = src_copy,
        });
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

test "WESL selective imports, aliases, namespace resolution, and symbol collision detection" {
    var lib = ShaderLibrary.init(std.testing.allocator);
    defer lib.deinit();

    try lib.register("game://math/vec_utils.wesl",
        \\struct VecPair { a: vec3<f32>, b: vec3<f32>, }
        \\fn helper_add(x: f32, y: f32) -> f32 { return x + y; }
        \\
    );
    try lib.register("game://math/extra.wesl",
        \\fn helper_add(x: f32, y: f32) -> f32 { return x * y; }
        \\
    );
    try lib.register("game://main.wesl",
        \\import math::vec_utils::{VecPair as Pair, helper_add as add_vals};
        \\fn use_it(p: Pair) -> f32 { return add_vals(p.a.x, p.b.y); }
        \\
    );

    var composed = try compose(std.testing.allocator, "game://main.wesl", lib.asResolver());
    defer composed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "alias Pair = VecPair;") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "return helper_add(p.a.x, p.b.y);") != null);

    // Namespace-qualified import: `import path as ns;`
    try lib.register("game://ns_user.wesl",
        \\import math::vec_utils as vu;
        \\fn f() -> f32 { return vu::helper_add(1.0, 2.0); }
        \\
    );
    var ns_comp = try compose(std.testing.allocator, "game://ns_user.wesl", lib.asResolver());
    defer ns_comp.deinit();
    try std.testing.expect(std.mem.indexOf(u8, ns_comp.source, "return helper_add(1.0, 2.0);") != null);

    // Missing selective symbol -> error + diagnostic:
    try lib.register("game://missing_sym.wesl", "import math::vec_utils::{DoesNotExist};\n");
    var diag: ?ShaderCompileDiagnostic = null;
    try std.testing.expectError(
        error.ShaderImportSymbolNotFound,
        composeWithDiagnostics(std.testing.allocator, "game://missing_sym.wesl", lib.asResolver(), .{}, &diag),
    );
    try std.testing.expect(diag != null);
    try std.testing.expectEqualStrings("game://missing_sym.wesl", diag.?.uri);
    try std.testing.expectEqual(@as(u32, 1), diag.?.line);
    std.testing.allocator.free(diag.?.uri);
    std.testing.allocator.free(diag.?.message);

    // Unaliased symbol collision -> error + diagnostic:
    try lib.register("game://collide.wesl",
        \\import math::vec_utils::{helper_add};
        \\import math::extra::{helper_add};
        \\
    );
    var col_diag: ?ShaderCompileDiagnostic = null;
    try std.testing.expectError(
        error.ShaderSymbolCollision,
        composeWithDiagnostics(std.testing.allocator, "game://collide.wesl", lib.asResolver(), .{}, &col_diag),
    );
    try std.testing.expect(col_diag != null);
    try std.testing.expectEqual(@as(u32, 2), col_diag.?.line);
    std.testing.allocator.free(col_diag.?.uri);
    std.testing.allocator.free(col_diag.?.message);
}

test "WESL typed specialization constants evaluate @if comparisons and inject const/override" {
    var lib = ShaderLibrary.init(std.testing.allocator);
    defer lib.deinit();

    try lib.register("game://spec.wesl",
        \\override MAX_LIGHTS: u32 = 1u;
        \\@if(MAX_LIGHTS > 2 && USE_FOG == true)
        \\fn fog_lights() -> u32 { return MAX_LIGHTS + EXTRA_BIAS; }
        \\@if(MAX_LIGHTS == 1)
        \\fn single_light() -> u32 { return 1u; }
        \\
    );

    var const_map = ShaderConstMap.init(std.testing.allocator);
    defer const_map.deinit();
    try const_map.put("MAX_LIGHTS", .{ .u32_val = 4 });
    try const_map.put("USE_FOG", .{ .bool_val = true });
    try const_map.put("EXTRA_BIAS", .{ .u32_val = 2 });

    const entries = try const_map.toOwnedEntries(std.testing.allocator);
    defer std.testing.allocator.free(entries);

    var comp = try composeWithFeatures(
        std.testing.allocator,
        "game://spec.wesl",
        lib.asResolver(),
        .{ .constants = entries },
    );
    defer comp.deinit();

    try std.testing.expect(std.mem.indexOf(u8, comp.source, "const MAX_LIGHTS: u32 = 4u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, comp.source, "const EXTRA_BIAS: u32 = 2u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, comp.source, "fn fog_lights()") != null);
    try std.testing.expect(std.mem.indexOf(u8, comp.source, "fn single_light()") == null);
}

test "ShaderReloadCache handles drainPublishedUpdates and removeSource invalidation" {
    var cache = ShaderReloadCache.init(std.testing.allocator);
    defer cache.deinit();

    _ = try cache.updateSource("game://dep.wesl", "fn dep_val() -> f32 { return 1.0; }\n", null, null);
    _ = try cache.updateSource("game://mat.wesl", "import dep;\nfn mat_main() -> f32 { return dep_val(); }\n", null, null);
    const idx = try cache.add("game://mat.wesl", .{});
    try std.testing.expectEqual(@as(u64, 1), cache.shaders.items[idx].revision);

    const upd = try cache.updateSource("game://dep.wesl", "fn dep_val() -> f32 { return 2.5; }\n", null, null);
    try std.testing.expectEqual(@as(usize, 1), upd.updated);
    try std.testing.expectEqual(@as(u64, 2), cache.shaders.items[idx].revision);

    const drained = try cache.drainPublishedUpdates(std.testing.allocator);
    defer freePublishedUpdates(std.testing.allocator, drained);
    try std.testing.expectEqual(@as(usize, 1), drained.len);
    try std.testing.expectEqualStrings("game://mat.wesl", drained[0].uri);
    try std.testing.expectEqual(@as(u64, 2), drained[0].revision);
    try std.testing.expect(std.mem.indexOf(u8, drained[0].source, "return 2.5;") != null);

    const drained_empty = try cache.drainPublishedUpdates(std.testing.allocator);
    defer freePublishedUpdates(std.testing.allocator, drained_empty);
    try std.testing.expectEqual(@as(usize, 0), drained_empty.len);

    const rem = try cache.removeSource("game://dep.wesl", null, null);
    try std.testing.expectEqual(@as(usize, 1), rem.failed);
    try std.testing.expectEqual(@as(usize, 1), rem.invalidated);
    try std.testing.expect(cache.shaders.items[idx].invalidated);
    try std.testing.expect(cache.shaders.items[idx].dirty);
    try std.testing.expectEqual(@as(u64, 2), cache.shaders.items[idx].revision);
}
