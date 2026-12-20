//! Canonical text encoding of an `AssetTemplate(T)` (A05.4, core slice).
//!
//! The encoding follows the animation graph format (A08.4): a line-oriented text document, a schema version in
//! the header, sections in a fixed order, and one canonical byte sequence per template. Text is reviewable in a
//! diff, and every float is written as its exact bit pattern, so a round trip cannot drift.
//!
//! Canonical rules:
//! - Records end with a single `\n`. Tokens are separated by exactly one space. A leading, trailing or doubled
//!   space is malformed.
//! - A name, URI, provider, field name, tag or string is a double-quoted token. Bytes `0x20..0x7e` are written as
//!   they are, except `"` and `\`. Every other byte, and those two, is written as `\xHH` in lowercase hex. A quoted
//!   token may contain spaces, so the reader takes a quoted token as one unit.
//! - An absent URI or provider is a bare `-`.
//! - Integers are decimal, with no sign for zero and no leading zeros. Floats are the 16 lowercase hex digits of
//!   their f64 bit pattern. An `f32` widens to `f64` exactly, so no precision is lost.
//! - Defaults are the reflected values of the component (`native.toValue`), one `default` record per field, in
//!   declaration order. An asset field reflects as its URI. Instancing overwrites asset fields, so that URI is
//!   informational only.
//!
//! Document layout. Sections appear in this order:
//! ```text
//! zengy-asset-template 1
//! name "<name>"
//! component "<namespace>" "<name>" <version>
//! ref "<field>" <required 0|1> <"uri" or -> <"provider" or ->    (repeated, declaration order)
//! default "<field>" <value>                                      (one per field, declaration order)
//! end
//! ```
//!
//! A value is a prefix token tree, read left to right:
//! - `n` null; `b0` or `b1` boolean; `i<dec>` signed; `u<dec>` unsigned; `f<16 hex>` float bits; `"..."` string.
//! - `a<count>` array, followed by `count` values.
//! - `o<count>` object, followed by `count` pairs of `"name" value`.
//! - `p0`, or `p1` followed by a value, for an optional.
//! - `t "<tag>"` tagged union, followed by `p0` or `p1 <value>` for its payload.
//!
//! Nesting is limited to `native.max_depth`. The reader checks it before it recurses.
//!
//! Validation split. `read` checks the syntax, the schema version, the component identity against `T`, the
//! reference field names and their asset type, duplicate names, URI syntax (`sources.AssetUri`, no resolution),
//! the default set (every field once, in declaration order) and the default values (`native.fromValue`). It never
//! loads an asset. A document that reads without error instances like the template it was written from.

const std = @import("std");
const engine = @import("engine");
const reference = @import("reference.zig");
const sources = @import("sources.zig");
const template = @import("template.zig");

const native = engine.reflection.native;
const ReflectValue = engine.ReflectValue;

/// First word of every document. The schema version follows it in decimal.
pub const MAGIC = "zengy-asset-template";

/// Schema version written by `write`. `read` accepts only this version.
pub const SCHEMA_VERSION: u32 = 1;

/// Errors reported by `write`. No partial output is returned on any error.
pub const WriteError = error{
    /// The output or the reflected value tree could not be allocated.
    OutOfMemory,
    /// A default is NaN or infinite. `read` rejects such values, so `write` refuses to produce them.
    NonFiniteDefault,
    /// The defaults nest deeper than `native.max_depth`.
    DepthExceeded,
};

/// Errors reported by `read`. Every error except `OutOfMemory` means the bytes are not a template of `T`.
pub const ReadError = error{
    /// The text is not a well-formed document: a bad header, an unknown or misplaced record, a wrong token count,
    /// a malformed token, a bad escape, a raw control byte, a missing `end`, or data after `end`.
    MalformedDocument,
    /// The header names a schema version other than `SCHEMA_VERSION`.
    UnsupportedSchemaVersion,
    /// The `component` record names a different namespace, name or version than the component `T`.
    ComponentMismatch,
    /// A `ref` or `default` record names a field that `T` does not have.
    UnknownField,
    /// A `ref` record names a field of `T` that is not an `AssetLease`.
    NotAnAssetField,
    /// A `ref` or `default` record names a field that an earlier record of the same kind already named.
    DuplicateField,
    /// The `default` records are not exactly the fields of `T`, each once, in declaration order.
    InvalidDefaultSet,
    /// A reference URI fails the URI syntax check, or its path escapes the root. Nothing is resolved.
    InvalidAssetUri,
    /// A `ref` record names an empty provider.
    InvalidProviderName,
    /// A default does not convert to its field: the wrong shape, out of range, non-finite, or a lease URI that
    /// the fixed lease storage cannot hold.
    InvalidDefault,
    /// The value tree nests deeper than `native.max_depth`.
    DepthExceeded,
    /// Memory for the template or for parsing could not be allocated. Nothing is returned.
    OutOfMemory,
};

/// Optional out-parameter for `read`. Written only when a line fails to parse, with the 1-based number of that line
/// (or of the last line read when the input ends early). Left untouched on success and for other errors.
pub const ReadDiagnostics = struct {
    /// 1-based number of the line that failed. `0` until a parse error sets it.
    line: u32 = 0,
};

/// Encodes `tpl` into the canonical text form.
///
/// Ownership: the returned slice belongs to the caller and is freed with `allocator.free`. `tpl` is only read.
/// The encoding is a pure function of the template, so equal templates produce equal bytes. `T` must declare
/// `reflection` metadata (`namespace`, `name`, `version`), because the document names its component.
/// Errors: `WriteError`. On any error nothing is returned and nothing is retained.
pub fn write(allocator: std.mem.Allocator, comptime T: type, tpl: *const template.AssetTemplate(T)) WriteError![]u8 {
    const identity = native.identityOf(T);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.print(allocator, "{s} {d}\n", .{ MAGIC, SCHEMA_VERSION });
    try out.appendSlice(allocator, "name ");
    try appendQuoted(allocator, &out, tpl.name);
    try out.append(allocator, '\n');

    try out.appendSlice(allocator, "component ");
    try appendQuoted(allocator, &out, identity.namespace);
    try out.append(allocator, ' ');
    try appendQuoted(allocator, &out, identity.name);
    try out.print(allocator, " {d}\n", .{identity.version});

    for (tpl.slots.items) |slot| {
        try out.appendSlice(allocator, "ref ");
        try appendQuoted(allocator, &out, slot.field);
        try out.print(allocator, " {d} ", .{@intFromBool(slot.required)});
        if (slot.uri) |uri| try appendQuoted(allocator, &out, uri) else try out.append(allocator, '-');
        try out.append(allocator, ' ');
        if (slot.provider) |provider| try appendQuoted(allocator, &out, provider) else try out.append(allocator, '-');
        try out.append(allocator, '\n');
    }

    var tree = try native.toValue(T, allocator, tpl.value);
    defer tree.deinit(allocator);
    for (tree.object) |*field| {
        try out.appendSlice(allocator, "default ");
        try appendQuoted(allocator, &out, field.name);
        try out.append(allocator, ' ');
        try appendValue(allocator, &out, &field.value, 1);
        try out.append(allocator, '\n');
    }

    try out.appendSlice(allocator, "end\n");
    return out.toOwnedSlice(allocator);
}

/// Decodes and validates `bytes` as a template of component `T`.
///
/// Ownership: the returned template belongs to the caller and is freed with `deinit`. `bytes` is borrowed only for
/// the call, and the template copies every string it keeps. Nothing is loaded or resolved, and no asset is retained.
/// On error nothing is returned and nothing is leaked; `diagnostics`, when given, is the only output that survives.
/// Errors: `ReadError`. The function does not panic on any input.
pub fn read(
    allocator: std.mem.Allocator,
    comptime T: type,
    bytes: []const u8,
    diagnostics: ?*ReadDiagnostics,
) ReadError!template.AssetTemplate(T) {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var parser: Parser = .{ .arena = scratch.allocator(), .bytes = bytes };
    const doc = parser.parseDocument(T) catch |err| {
        if (diagnostics) |d| {
            if (err != error.OutOfMemory) d.line = parser.line;
        }
        return err;
    };

    const root: ReflectValue = .{ .object = doc.fields };
    const value = native.fromValue(T, &root) catch return error.InvalidDefault;

    var tpl = try template.AssetTemplate(T).init(allocator, doc.name, value);
    errdefer tpl.deinit();
    for (doc.refs) |ref| {
        tpl.declareRef(ref.field, .{ .uri = ref.uri, .required = ref.required, .provider = ref.provider }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Every reference was checked while its record was read, so no other error is expected here.
            else => return error.MalformedDocument,
        };
    }
    return tpl;
}

/// Fingerprint of cooked template bytes: `std.hash.XxHash64` with seed 0 over `bytes`.
///
/// The algorithm is fixed by its specification, so the value is the same across builds and toolchains. Equal
/// bytes give equal fingerprints, and any change to a reference, a default or the header changes the bytes and,
/// with overwhelming probability, the fingerprint. It is 64 bits, so it is a cache key, not a proof of identity.
/// Does not allocate.
pub fn fingerprint(bytes: []const u8) u64 {
    return std.hash.XxHash64.hash(0, bytes);
}

/// Appends `bytes` as a quoted token, escaping every byte outside `0x20..0x7e` and the two quote-breaking bytes.
fn appendQuoted(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) error{OutOfMemory}!void {
    try out.append(allocator, '"');
    for (bytes) |c| {
        if (c >= 0x20 and c <= 0x7e and c != '"' and c != '\\') {
            try out.append(allocator, c);
        } else {
            try out.print(allocator, "\\x{x:0>2}", .{c});
        }
    }
    try out.append(allocator, '"');
}

/// Appends the tokens of `value`, without a leading or trailing space. `depth` is the nesting level of `value`.
fn appendValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: *const ReflectValue, depth: u32) WriteError!void {
    if (depth > native.max_depth) return error.DepthExceeded;
    switch (value.*) {
        .null => try out.append(allocator, 'n'),
        .boolean => |flag| try out.appendSlice(allocator, if (flag) "b1" else "b0"),
        .signed => |v| try out.print(allocator, "i{d}", .{v}),
        .unsigned => |v| try out.print(allocator, "u{d}", .{v}),
        .float => |v| {
            if (!std.math.isFinite(v)) return error.NonFiniteDefault;
            try out.print(allocator, "f{x:0>16}", .{@as(u64, @bitCast(v))});
        },
        .string => |text| try appendQuoted(allocator, out, text),
        .array => |items| {
            try out.print(allocator, "a{d}", .{items.len});
            for (items) |*item| {
                try out.append(allocator, ' ');
                try appendValue(allocator, out, item, depth + 1);
            }
        },
        .object => |fields| {
            try out.print(allocator, "o{d}", .{fields.len});
            for (fields) |*field| {
                try out.append(allocator, ' ');
                try appendQuoted(allocator, out, field.name);
                try out.append(allocator, ' ');
                try appendValue(allocator, out, &field.value, depth + 1);
            }
        },
        .optional => |maybe| try appendPresence(allocator, out, maybe, depth),
        .tagged => |tagged| {
            try out.appendSlice(allocator, "t ");
            try appendQuoted(allocator, out, tagged.tag);
            try out.append(allocator, ' ');
            try appendPresence(allocator, out, tagged.value, depth);
        },
    }
}

/// Appends `p0`, or `p1` followed by the payload. The payload is at `depth + 1`.
fn appendPresence(allocator: std.mem.Allocator, out: *std.ArrayList(u8), payload: ?*ReflectValue, depth: u32) WriteError!void {
    if (payload) |child| {
        try out.appendSlice(allocator, "p1 ");
        try appendValue(allocator, out, child, depth + 1);
    } else {
        try out.appendSlice(allocator, "p0");
    }
}

/// Returns the value of one lowercase hex digit, or `null` for any other byte.
fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

/// Returns `true` when `text` is a non-empty run of decimal digits with no leading zero, except for `0` itself.
fn isCanonicalDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (c < '0' or c > '9') return false;
    }
    return text.len == 1 or text[0] != '0';
}

/// Parses a canonical unsigned decimal. Returns `null` for signs, leading zeros, other bytes or overflow.
fn parseUnsigned(comptime T: type, text: []const u8) ?T {
    if (!isCanonicalDigits(text)) return null;
    return std.fmt.parseInt(T, text, 10) catch null;
}

/// Parses a canonical signed decimal. `-0` and leading zeros are not canonical. Returns `null` when invalid.
fn parseSigned(text: []const u8) ?i64 {
    const negative = text.len > 0 and text[0] == '-';
    const digits = if (negative) text[1..] else text;
    if (!isCanonicalDigits(digits)) return null;
    if (negative and digits[0] == '0') return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// Parses exactly 16 lowercase hex digits as the bit pattern of an f64. Returns `null` for any other text.
fn parseBits(text: []const u8) ?u64 {
    if (text.len != 16) return null;
    var bits: u64 = 0;
    for (text) |c| {
        const digit = hexValue(c) orelse return null;
        bits = (bits << 4) | @as(u64, digit);
    }
    return bits;
}

/// Parses the required flag: `0` or `1`. Returns `null` for anything else.
fn parseFlag(text: []const u8) ?bool {
    if (std.mem.eql(u8, text, "0")) return false;
    if (std.mem.eql(u8, text, "1")) return true;
    return null;
}

/// Field names of the struct `T`, in declaration order.
fn fieldNames(comptime T: type) [@typeInfo(T).@"struct".field_names.len][]const u8 {
    const info = @typeInfo(T).@"struct";
    var names: [info.field_names.len][]const u8 = undefined;
    for (info.field_names, 0..) |name, i| names[i] = name;
    return names;
}

/// Checks that `name` is an `AssetLease(U)` field of `T`. Errors: `UnknownField`, `NotAnAssetField`.
fn checkRefField(comptime T: type, name: []const u8) ReadError!void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field_name, FieldType| {
        if (std.mem.eql(u8, field_name, name)) {
            if (comptime reference.isAssetLease(FieldType)) return;
            return error.NotAnAssetField;
        }
    }
    return error.UnknownField;
}

/// Normalizes a reference URI as `AssetTemplate.declareRef` does, without resolving it.
/// Errors: `InvalidAssetUri` for bad syntax or a path that escapes the root, `OutOfMemory`.
fn normalizeUri(arena: std.mem.Allocator, raw: []const u8) ReadError![]const u8 {
    return sources.AssetUri.normalize(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidAssetUri,
    };
}

/// One line of a document, read left to right. Tokens are separated by exactly one space.
const Line = struct {
    text: []const u8,
    /// Byte offset of the next unread byte of `text`. Zero before the first token.
    pos: usize = 0,

    /// Returns the next token: a quoted token including its quotes, or a run of bytes up to the next space.
    fn token(self: *Line) ReadError![]const u8 {
        if (self.pos != 0) {
            if (self.pos >= self.text.len or self.text[self.pos] != ' ') return error.MalformedDocument;
            self.pos += 1;
        }
        if (self.pos >= self.text.len or self.text[self.pos] == ' ') return error.MalformedDocument;

        const start = self.pos;
        if (self.text[start] != '"') {
            var end = start;
            while (end < self.text.len and self.text[end] != ' ') end += 1;
            self.pos = end;
            return self.text[start..end];
        }

        var i = start + 1;
        while (true) {
            if (i >= self.text.len) return error.MalformedDocument;
            const c = self.text[i];
            if (c == '"') break;
            if (c == '\\') {
                if (i + 3 >= self.text.len or self.text[i + 1] != 'x') return error.MalformedDocument;
                if (hexValue(self.text[i + 2]) == null or hexValue(self.text[i + 3]) == null) return error.MalformedDocument;
                i += 4;
            } else {
                if (c < 0x20 or c > 0x7e) return error.MalformedDocument;
                i += 1;
            }
        }
        self.pos = i + 1;
        return self.text[start..self.pos];
    }

    /// Returns the next token, which must not be quoted.
    fn bare(self: *Line) ReadError![]const u8 {
        const token_text = try self.token();
        if (token_text[0] == '"') return error.MalformedDocument;
        return token_text;
    }

    /// Fails unless every token of the line has been read.
    fn expectEnd(self: *const Line) ReadError!void {
        if (self.pos != self.text.len) return error.MalformedDocument;
    }
};

/// A `ref` record after parsing. Its URI is already normalized.
const Ref = struct {
    field: []const u8,
    required: bool,
    uri: ?[]const u8,
    provider: ?[]const u8,
};

/// The parsed document, before it is turned into a template.
const Document = struct {
    name: []u8,
    refs: []const Ref,
    /// Default fields in declaration order, as the object `fromValue` converts.
    fields: []ReflectValue.ObjectField,
};

/// Line parser. Scratch values come from `arena`, and the parser does not keep them past `read`.
const Parser = struct {
    arena: std.mem.Allocator,
    bytes: []const u8,
    /// Byte offset of the next unread line.
    pos: usize = 0,
    /// Number of the last line read.
    line: u32 = 0,

    fn parseDocument(self: *Parser, comptime T: type) ReadError!Document {
        const identity = comptime native.identityOf(T);
        const field_names = comptime fieldNames(T);

        var line = try self.nextLine();
        if (!std.mem.eql(u8, try line.bare(), MAGIC)) return error.MalformedDocument;
        const version = parseUnsigned(u32, try line.bare()) orelse return error.MalformedDocument;
        try line.expectEnd();
        if (version != SCHEMA_VERSION) return error.UnsupportedSchemaVersion;

        line = try self.nextLine();
        try expectKeyword(&line, "name");
        const name = try self.quotedToken(&line);
        try line.expectEnd();

        line = try self.nextLine();
        try expectKeyword(&line, "component");
        const namespace = try self.quotedToken(&line);
        const component_name = try self.quotedToken(&line);
        const component_version = parseUnsigned(u32, try line.bare()) orelse return error.MalformedDocument;
        try line.expectEnd();
        if (!std.mem.eql(u8, namespace, identity.namespace) or
            !std.mem.eql(u8, component_name, identity.name) or
            component_version != identity.version)
        {
            return error.ComponentMismatch;
        }

        var refs: std.ArrayList(Ref) = .empty;
        var fields: std.ArrayList(ReflectValue.ObjectField) = .empty;
        var in_defaults = false;
        while (true) {
            line = try self.nextLine();
            const keyword = try line.bare();
            if (std.mem.eql(u8, keyword, "ref")) {
                if (in_defaults) return error.MalformedDocument;
                try refs.append(self.arena, try self.readRef(T, &line, refs.items));
            } else if (std.mem.eql(u8, keyword, "default")) {
                in_defaults = true;
                try fields.append(self.arena, try self.readDefault(&field_names, &line, fields.items));
            } else if (std.mem.eql(u8, keyword, "end")) {
                try line.expectEnd();
                break;
            } else {
                return error.MalformedDocument;
            }
        }

        // Anything after `end` is not part of the document.
        if (self.pos != self.bytes.len) return error.MalformedDocument;
        // Every field must have exactly one default, so that `fromValue` never fills a field from a Zig default.
        if (fields.items.len != field_names.len) return error.InvalidDefaultSet;

        return .{
            .name = name,
            .refs = try refs.toOwnedSlice(self.arena),
            .fields = try fields.toOwnedSlice(self.arena),
        };
    }

    /// Returns the next line without its `\n`. Errors: `MalformedDocument` at end of input, or when the last line
    /// has no newline (a truncated document).
    fn nextLine(self: *Parser) ReadError!Line {
        if (self.pos >= self.bytes.len) return error.MalformedDocument;
        self.line += 1;
        const end = std.mem.indexOfScalarPos(u8, self.bytes, self.pos, '\n') orelse return error.MalformedDocument;
        const text = self.bytes[self.pos..end];
        self.pos = end + 1;
        return .{ .text = text };
    }

    /// Reads the rest of a `ref` record. Errors: `UnknownField`, `NotAnAssetField`, `DuplicateField`,
    /// `InvalidProviderName`, `InvalidAssetUri`, `MalformedDocument`, `OutOfMemory`.
    fn readRef(self: *Parser, comptime T: type, line: *Line, previous: []const Ref) ReadError!Ref {
        const field = try self.quotedToken(line);
        const required = parseFlag(try line.bare()) orelse return error.MalformedDocument;
        const raw_uri = try self.optionalQuoted(line);
        const provider = try self.optionalQuoted(line);
        try line.expectEnd();

        try checkRefField(T, field);
        for (previous) |ref| {
            if (std.mem.eql(u8, ref.field, field)) return error.DuplicateField;
        }
        if (provider) |name| {
            if (name.len == 0) return error.InvalidProviderName;
        }
        var uri: ?[]const u8 = null;
        if (raw_uri) |raw| uri = try normalizeUri(self.arena, raw);
        return .{ .field = field, .required = required, .uri = uri, .provider = provider };
    }

    /// Reads the rest of a `default` record. Defaults must name the fields in declaration order, each once.
    /// Errors: `UnknownField`, `DuplicateField`, `InvalidDefaultSet`, `DepthExceeded`, `MalformedDocument`, `OutOfMemory`.
    fn readDefault(
        self: *Parser,
        field_names: []const []const u8,
        line: *Line,
        previous: []const ReflectValue.ObjectField,
    ) ReadError!ReflectValue.ObjectField {
        const name = try self.quotedToken(line);
        if (!containsName(field_names, name)) return error.UnknownField;
        for (previous) |prev| {
            if (std.mem.eql(u8, prev.name, name)) return error.DuplicateField;
        }
        const index = previous.len;
        if (index >= field_names.len or !std.mem.eql(u8, field_names[index], name)) return error.InvalidDefaultSet;
        const value = try self.readValue(line, 1);
        try line.expectEnd();
        return .{ .name = name, .value = value };
    }

    /// Reads one value tree at nesting level `depth`. Errors: `DepthExceeded`, `MalformedDocument`, `OutOfMemory`.
    fn readValue(self: *Parser, line: *Line, depth: u32) ReadError!ReflectValue {
        if (depth > native.max_depth) return error.DepthExceeded;
        const token_text = try line.token();
        if (token_text[0] == '"') return .{ .string = try self.unquote(token_text) };
        if (std.mem.eql(u8, token_text, "n")) return .null;
        if (std.mem.eql(u8, token_text, "b0")) return .{ .boolean = false };
        if (std.mem.eql(u8, token_text, "b1")) return .{ .boolean = true };
        if (std.mem.eql(u8, token_text, "t")) {
            const tag = try self.quotedToken(line);
            const payload = try self.presence(try line.bare(), line, depth + 1);
            return .{ .tagged = .{ .tag = tag, .value = payload } };
        }

        const body = token_text[1..];
        switch (token_text[0]) {
            'i' => {
                const v = parseSigned(body) orelse return error.MalformedDocument;
                return .{ .signed = v };
            },
            'u' => {
                const v = parseUnsigned(u64, body) orelse return error.MalformedDocument;
                return .{ .unsigned = v };
            },
            'f' => {
                const bits = parseBits(body) orelse return error.MalformedDocument;
                const v: f64 = @bitCast(bits);
                return .{ .float = v };
            },
            'a' => {
                const count = parseUnsigned(u32, body) orelse return error.MalformedDocument;
                var items: std.ArrayList(ReflectValue) = .empty;
                var i: u32 = 0;
                while (i < count) : (i += 1) {
                    try items.append(self.arena, try self.readValue(line, depth + 1));
                }
                return .{ .array = try items.toOwnedSlice(self.arena) };
            },
            'o' => {
                const count = parseUnsigned(u32, body) orelse return error.MalformedDocument;
                var fields: std.ArrayList(ReflectValue.ObjectField) = .empty;
                var i: u32 = 0;
                while (i < count) : (i += 1) {
                    const name = try self.quotedToken(line);
                    for (fields.items) |prev| {
                        if (std.mem.eql(u8, prev.name, name)) return error.DuplicateField;
                    }
                    const value = try self.readValue(line, depth + 1);
                    try fields.append(self.arena, .{ .name = name, .value = value });
                }
                return .{ .object = try fields.toOwnedSlice(self.arena) };
            },
            'p' => return .{ .optional = try self.presence(token_text, line, depth + 1) },
            else => return error.MalformedDocument,
        }
    }

    /// Interprets a `p0` or `p1` marker. For `p1` the payload is read at `depth`.
    fn presence(self: *Parser, marker: []const u8, line: *Line, depth: u32) ReadError!?*ReflectValue {
        if (std.mem.eql(u8, marker, "p0")) return null;
        if (!std.mem.eql(u8, marker, "p1")) return error.MalformedDocument;
        const child = try self.arena.create(ReflectValue);
        child.* = try self.readValue(line, depth);
        return child;
    }

    /// Reads a quoted token and returns its decoded bytes. Errors: `MalformedDocument`, `OutOfMemory`.
    fn quotedToken(self: *Parser, line: *Line) ReadError![]u8 {
        const token_text = try line.token();
        if (token_text[0] != '"') return error.MalformedDocument;
        return self.unquote(token_text);
    }

    /// Reads a quoted token or a bare `-`. Returns `null` for `-`.
    fn optionalQuoted(self: *Parser, line: *Line) ReadError!?[]u8 {
        const token_text = try line.token();
        if (std.mem.eql(u8, token_text, "-")) return null;
        if (token_text[0] != '"') return error.MalformedDocument;
        return try self.unquote(token_text);
    }

    /// Decodes a quoted token, including its quotes, into the arena. The token was checked by `Line.token`.
    fn unquote(self: *Parser, token_text: []const u8) ReadError![]u8 {
        if (token_text.len < 2 or token_text[0] != '"' or token_text[token_text.len - 1] != '"') {
            return error.MalformedDocument;
        }
        const body = token_text[1 .. token_text.len - 1];
        const out = try self.arena.alloc(u8, body.len);
        var i: usize = 0;
        var n: usize = 0;
        while (i < body.len) {
            if (body[i] == '\\') {
                if (i + 3 >= body.len or body[i + 1] != 'x') return error.MalformedDocument;
                const hi = hexValue(body[i + 2]) orelse return error.MalformedDocument;
                const lo = hexValue(body[i + 3]) orelse return error.MalformedDocument;
                out[n] = (hi << 4) | lo;
                i += 4;
            } else {
                out[n] = body[i];
                i += 1;
            }
            n += 1;
        }
        return out[0..n];
    }
};

/// Returns `true` when `name` is one of `field_names`.
fn containsName(field_names: []const []const u8, name: []const u8) bool {
    for (field_names) |field_name| {
        if (std.mem.eql(u8, field_name, name)) return true;
    }
    return false;
}

/// Checks that `line` begins with `keyword`. Errors: `MalformedDocument`.
fn expectKeyword(line: *Line, keyword: []const u8) ReadError!void {
    if (!std.mem.eql(u8, try line.bare(), keyword)) return error.MalformedDocument;
}
