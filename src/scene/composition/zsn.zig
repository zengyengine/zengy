//! ZSN, the textual scene notation (A06.4): a hand-written lexer and recursive-descent parser that
//! turns one document into the canonical composition `Definition`, the same value `Builder.finish`
//! returns. The parser builds through the `Builder` API (`entity`, `componentFromValue`, `relation`,
//! `assetDependency`, `finish`), so equal documents and equal Zig builds have equal fingerprints.
//!
//! Version 1 grammar. `//` starts a comment that runs to the end of the line:
//! ```text
//! document  = "zsn" INTEGER ";" "scene" NAME "{" entity* "}"
//! entity    = "entity" NODE_ID "{" member* "}"
//! member    = entity | component | relation
//! component = TYPE "{" [field ("," field)* [","]] "}"
//! field     = NAME ":" value
//! relation  = "relation" ["required"] TYPE "->" "@entity" "(" NODE_ID ")" ";"
//! TYPE      = NAME ("." NAME)+ ["@" INTEGER]            namespace.name with an optional version
//! NODE_ID   = NAME | STRING                             NAME is [A-Za-z_][A-Za-z0-9_]*
//! value     = "null" | "true" | "false" | NUMBER | STRING | NAME
//!           | NAME "(" [value] ")"                      union variant; "()" is a payload-less variant
//!           | "some" "(" value ")"                      present optional value
//!           | "[" [value ("," value)* [","]] "]"
//!           | "{" [field ("," field)* [","]] "}"
//!           | "@asset" "(" STRING ")"                   asset URI, recorded as an asset dependency
//! ```
//!
//! Rules:
//! - Values use the reflected form of the component schema. An optional field takes `null` or
//!   `some(value)`; a bare value for an optional field is rejected. An enum takes its bare name.
//!   Absent fields take their declared defaults, so the parsed definition is canonical and needs
//!   no `canonicalize` step before fingerprinting or lowering.
//! - A relation belongs to its source entity. Its target is a node id of the same scene and may be
//!   declared later in the document.
//! - Reserved for A06.5 and rejected with `error.UnsupportedFeature`: `include`, `patch`, scene
//!   parameters, and `@entity` inside a component value. `$name` is not a token, so it is a syntax error.
//! - Node ids and relation targets may be quoted when they contain characters outside NAME.
//! - The same `@asset` URI used several times in one scene is recorded as one dependency.
//! - The parser never loads assets. URIs stay plain strings for the A05 resolver.
//!
//! The canonical writer, which prints a `Definition` in this grammar, lives in `zsn_writer.zig`.
//!
//! Ownership: `parse` returns a `Definition` that owns its memory. The source and the optional
//! diagnostic are borrowed for the duration of the call only. Every temporary allocation lives in one
//! scratch arena, so no path leaks, including failures at any allocation.

const std = @import("std");
const engine = @import("engine");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const builder_mod = @import("builder.zig");
const validate = @import("validate.zig");
const lex = @import("zsn_lexer.zig");

const ReflectValue = engine.ReflectValue;
const Builder = builder_mod.Builder;
const NodeRef = builder_mod.NodeRef;
const Definition = definition.Definition;
const TypeRef = definition.TypeRef;
const Token = lex.Token;
const Tag = lex.Tag;

/// The only ZSN version this parser reads. Other versions fail with `error.UnsupportedVersion`.
pub const supported_version: u32 = 1;

/// Bounds on the work and the stack depth of one parse. Exceeding a bound fails with `LimitExceeded`
/// or `NestingTooDeep` and never overflows the stack.
pub const Limits = struct {
    /// Largest accepted document, in bytes.
    max_source_bytes: usize = 1 << 20,
    /// Deepest accepted nesting of entities, arrays, objects and union or optional payloads.
    max_nesting: u32 = 64,
    /// Largest number of entities in one scene.
    max_nodes: u32 = 1 << 14,
};

/// Options of `parse`.
pub const Options = struct {
    /// Name shown in diagnostics, such as a file path. Borrowed; the default is "<memory>".
    source_name: []const u8 = "<memory>",
    /// Resource bounds for this parse.
    limits: Limits = .{},
};

/// Location and reason of a failed parse. `parse` fills it only when the caller passes one.
pub const ParseDiagnostic = struct {
    /// `Options.source_name` of the failed parse. Borrowed from the caller.
    source_name: []const u8 = "",
    /// 1-based line of the failure, or 0 when the failure has no source location (out of memory).
    line: u32 = 0,
    /// 1-based column of the failure in bytes, or 0 when unknown.
    column: u32 = 0,
    /// Short English description. Points at static text, so it outlives the call.
    message: []const u8 = "",
    /// Offending token, node id or kind, as written. Borrowed from the source; empty when none applies.
    subject: []const u8 = "",
};

/// Every failure of `parse`: the lexer errors, the structural and catalog errors of `definition.Error`
/// (for example `UnknownComponentType` or `RequiredRelationCycle`), and the errors below.
pub const ParseError = definition.Error || lex.LexError || error{
    /// A word is not part of the grammar where it appears, such as a misspelled `scene` or `entity`.
    UnknownKeyword,
    /// A field, array item or payload has no value before its separator or closing bracket.
    MissingValue,
    /// One component block or object names the same field twice.
    DuplicateField,
    /// The `zsn` header names a version this parser does not read.
    UnsupportedVersion,
    /// The document uses a construct reserved for A06.5, such as `include`, `patch` or scene parameters.
    UnsupportedFeature,
    /// Entities, arrays, objects or payloads nest deeper than `Limits.max_nesting`.
    NestingTooDeep,
    /// The document, its entity count or the number of entities exceeds a `Limits` bound.
    LimitExceeded,
};

/// Parses one ZSN document into a canonical `Definition`. `catalog` decides which component and
/// relation kinds exist and how their values are normalized, exactly as it does for lowering.
/// Ownership: the caller owns the returned definition and calls `deinit`. `source` and `diagnostic`
/// are only read or written during the call. Errors: every error in `ParseError`; `diagnostic`
/// receives the location of the first failure when it is not null.
pub fn parse(
    allocator: std.mem.Allocator,
    source: []const u8,
    catalog: *const binding.Catalog,
    options: Options,
    diagnostic: ?*ParseDiagnostic,
) ParseError!Definition {
    if (diagnostic) |details| details.* = .{ .source_name = options.source_name };
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var parser: Parser = .{
        .source = source,
        .source_name = options.source_name,
        .lexer = .{ .source = source },
        .scratch = scratch.allocator(),
        .limits = options.limits,
        .catalog = catalog,
        .diagnostic = diagnostic,
    };
    if (source.len > options.limits.max_source_bytes) {
        return parser.fail(error.LimitExceeded, 0, "document is larger than the max_source_bytes limit", "");
    }
    return parser.run(allocator);
}

/// A relation whose target may not be declared yet. Resolved after the whole scene is read.
const PendingRelation = struct {
    source: NodeRef,
    kind: TypeRef,
    kind_offset: usize,
    /// Decoded node id, used for lookup.
    target: []const u8,
    /// Source text of the target token, used in diagnostics.
    target_text: []const u8,
    target_offset: usize,
    required: bool,
};

/// A declared entity: its builder handle and the offset of its id, for diagnostics.
const EntityInfo = struct {
    ref: NodeRef,
    offset: usize,
};

const Position = struct {
    line: u32,
    column: u32,
};

/// Recursive-descent parser state. Every temporary value lives in `scratch`; the definition is built
/// in the builder's own arena, which `Definition` takes over.
const Parser = struct {
    source: []const u8,
    source_name: []const u8,
    lexer: lex.Lexer,
    token: Token = .{ .tag = .eof, .offset = 0, .text = "" },
    scratch: std.mem.Allocator,
    limits: Limits,
    catalog: *const binding.Catalog,
    diagnostic: ?*ParseDiagnostic,
    builder: *Builder = undefined,
    scene_offset: usize = 0,
    entities: std.StringHashMapUnmanaged(EntityInfo) = .empty,
    assets: std.StringHashMapUnmanaged(void) = .empty,
    pending: std.ArrayList(PendingRelation) = .empty,
    entity_count: u32 = 0,

    fn run(self: *Parser, allocator: std.mem.Allocator) ParseError!Definition {
        try self.advance();

        if (!isWord(self.token, "zsn")) {
            return self.fail(error.SyntaxError, self.token.offset, "document must start with 'zsn <version>;'", self.token.text);
        }
        try self.advance();
        if (self.token.tag != .integer) return self.unexpected("expected the ZSN version number");
        const version_token = self.token;
        const version = std.fmt.parseInt(u32, version_token.text, 10) catch 0;
        if (version != supported_version) {
            return self.fail(error.UnsupportedVersion, version_token.offset, "unsupported ZSN version", version_token.text);
        }
        try self.advance();
        _ = try self.expect(.semicolon, "expected ';' after the version");

        if (!isWord(self.token, "scene")) {
            if (self.token.tag == .identifier) {
                return self.fail(error.UnknownKeyword, self.token.offset, "expected the 'scene' keyword", self.token.text);
            }
            return self.unexpected("expected the 'scene' keyword");
        }
        self.scene_offset = self.token.offset;
        try self.advance();
        if (self.token.tag != .identifier) return self.unexpected("expected a scene name");
        const name = self.token.text;
        try self.advance();
        if (self.token.tag == .left_paren) {
            return self.fail(error.UnsupportedFeature, self.token.offset, "scene parameters are reserved for template instancing (A06.5)", "");
        }
        _ = try self.expect(.left_brace, "expected '{' after the scene name");

        var builder = try Builder.init(allocator, name);
        defer builder.deinit();
        self.builder = &builder;

        while (self.token.tag != .right_brace) {
            if (self.token.tag != .identifier) return self.unexpected("expected 'entity' inside the scene");
            try self.rejectReserved();
            if (!isWord(self.token, "entity")) {
                return self.fail(error.UnknownKeyword, self.token.offset, "expected 'entity' inside the scene", self.token.text);
            }
            try self.advance();
            try self.parseEntity(null, 1);
        }
        try self.advance();
        if (self.token.tag != .eof) return self.unexpected("unexpected text after the scene");

        try self.resolveRelations();
        var built = builder.finish() catch |err| {
            return self.fail(err, self.scene_offset, "scene failed structural checks", "");
        };
        errdefer built.deinit();

        var detail: validate.Diagnostic = .{};
        validate.checkDefinition(self.scratch, built.structure(), self.catalog, &detail) catch |err| {
            return self.fail(err, self.subjectOffset(detail.subject), "scene failed catalog checks", "");
        };
        return built;
    }

    fn parseEntity(self: *Parser, parent: ?NodeRef, depth: u32) ParseError!void {
        if (depth > self.limits.max_nesting) {
            return self.fail(error.NestingTooDeep, self.token.offset, "entities are nested too deeply", "");
        }
        const id_token = self.token;
        const id: []const u8 = switch (id_token.tag) {
            .identifier => id_token.text,
            .string => try self.decode(id_token),
            else => return self.unexpected("expected a node id after 'entity'"),
        };
        if (!definition.isValidNodeId(id)) {
            return self.fail(error.InvalidNodeId, id_token.offset, "node id allows letters, digits, '_', '-' and '.' (max 128 bytes)", id_token.text);
        }
        if (self.entities.contains(id)) {
            return self.fail(error.DuplicateNodeId, id_token.offset, "node id is already used in this scene", id_token.text);
        }
        if (self.entity_count >= self.limits.max_nodes) {
            return self.fail(error.LimitExceeded, id_token.offset, "scene has more entities than the max_nodes limit", id_token.text);
        }
        try self.advance();
        _ = try self.expect(.left_brace, "expected '{' after the entity id");

        const ref = self.builder.entity(id, parent) catch |err| {
            return self.fail(err, id_token.offset, "entity could not be added", id_token.text);
        };
        try self.entities.put(self.scratch, id, .{ .ref = ref, .offset = id_token.offset });
        self.entity_count += 1;

        try self.parseMembers(ref, depth);
        _ = try self.expect(.right_brace, "expected '}' to close the entity");
    }

    fn parseMembers(self: *Parser, node: NodeRef, depth: u32) ParseError!void {
        while (self.token.tag != .right_brace) {
            if (self.token.tag != .identifier) return self.unexpected("expected a component, relation or entity");
            try self.rejectReserved();
            if (isWord(self.token, "entity")) {
                try self.advance();
                try self.parseEntity(node, depth + 1);
            } else if (isWord(self.token, "relation")) {
                try self.advance();
                try self.parseRelation(node);
            } else {
                try self.parseComponent(node, depth + 1);
            }
        }
    }

    fn parseComponent(self: *Parser, node: NodeRef, depth: u32) ParseError!void {
        if (depth > self.limits.max_nesting) {
            return self.fail(error.NestingTooDeep, self.token.offset, "components are nested too deeply", "");
        }
        const first = self.token;
        try self.advance();
        if (self.token.tag != .dot and self.token.tag != .at and self.token.tag != .left_brace) {
            return self.fail(error.UnknownKeyword, first.offset, "unknown keyword; a component needs a namespace, as in 'game.Health { ... }'", first.text);
        }
        const type_ref = try self.parseTypeRef(first);
        if (self.catalog.component(type_ref) == null) {
            return self.fail(error.UnknownComponentType, first.offset, "component type is not registered in the catalog", type_ref.name);
        }
        _ = try self.expect(.left_brace, "expected '{' after the component type");
        const fields = try self.parseFields(depth);
        const value: ReflectValue = .{ .object = fields };
        self.builder.componentFromValue(node, self.catalog, type_ref, &value) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.DuplicateComponent => self.fail(err, first.offset, "node already has a component of this type", type_ref.name),
            error.UnknownComponentType => self.fail(err, first.offset, "component type is not registered in the catalog", type_ref.name),
            else => self.fail(error.InvalidComponentValue, first.offset, "component value does not match its schema (unknown or missing field, wrong type, or out of range)", type_ref.name),
        };
    }

    fn parseRelation(self: *Parser, source: NodeRef) ParseError!void {
        var required = false;
        if (isWord(self.token, "required")) {
            required = true;
            try self.advance();
        }
        const first = self.token;
        if (first.tag != .identifier) return self.unexpected("expected a relation kind");
        try self.advance();
        const kind = try self.parseTypeRef(first);
        if (self.catalog.relation(kind) == null) {
            return self.fail(error.UnknownRelationType, first.offset, "relation type is not registered in the catalog", kind.name);
        }
        _ = try self.expect(.arrow, "expected '->' after the relation kind");
        _ = try self.expect(.at, "expected '@entity(\"id\")' as the relation target");
        if (!isWord(self.token, "entity")) return self.unexpected("expected 'entity' after '@'");
        try self.advance();
        _ = try self.expect(.left_paren, "expected '(' after '@entity'");
        const target = self.token;
        const target_id: []const u8 = switch (target.tag) {
            .identifier => target.text,
            .string => try self.decode(target),
            else => return self.unexpected("expected a node id as the relation target"),
        };
        try self.advance();
        _ = try self.expect(.right_paren, "expected ')' after the relation target");
        _ = try self.expect(.semicolon, "expected ';' after the relation");
        try self.pending.append(self.scratch, .{
            .source = source,
            .kind = kind,
            .kind_offset = first.offset,
            .target = target_id,
            .target_text = target.text,
            .target_offset = target.offset,
            .required = required,
        });
    }

    /// Reads a namespace-qualified name with an optional `@version`. The first segment is already consumed.
    fn parseTypeRef(self: *Parser, first: Token) ParseError!TypeRef {
        var last_dot: ?usize = null;
        var name = first.text;
        while (self.token.tag == .dot) {
            last_dot = self.token.offset;
            try self.advance();
            if (self.token.tag != .identifier) return self.unexpected("expected a name after '.'");
            name = self.token.text;
            try self.advance();
        }
        const dot = last_dot orelse {
            return self.fail(error.SyntaxError, first.offset, "a kind needs a namespace, as in 'game.Health'", first.text);
        };
        var version: u32 = 1;
        if (self.token.tag == .at) {
            try self.advance();
            if (self.token.tag != .integer) return self.unexpected("expected a version number after '@'");
            version = std.fmt.parseInt(u32, self.token.text, 10) catch {
                return self.fail(error.InvalidNumber, self.token.offset, "version is out of range", self.token.text);
            };
            try self.advance();
        }
        return .{ .namespace = self.source[first.offset..dot], .name = name, .version = version };
    }

    /// Reads `name: value` pairs up to and including the closing brace. The opening brace is consumed.
    fn parseFields(self: *Parser, depth: u32) ParseError![]ReflectValue.ObjectField {
        var fields: std.ArrayList(ReflectValue.ObjectField) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        while (self.token.tag != .right_brace) {
            const name = self.token;
            if (name.tag != .identifier) return self.unexpected("expected a field name");
            if (seen.contains(name.text)) {
                return self.fail(error.DuplicateField, name.offset, "field is set more than once", name.text);
            }
            try seen.put(self.scratch, name.text, {});
            try self.advance();
            _ = try self.expect(.colon, "expected ':' after the field name");
            const value = try self.parseValue(depth + 1);
            try fields.append(self.scratch, .{ .name = try self.scratch.dupe(u8, name.text), .value = value });
            if (self.token.tag == .comma) {
                try self.advance();
            } else if (self.token.tag != .right_brace) {
                return self.unexpected("expected ',' or '}' after the field value");
            }
        }
        try self.advance();
        return fields.toOwnedSlice(self.scratch);
    }

    fn parseValue(self: *Parser, depth: u32) ParseError!ReflectValue {
        if (depth > self.limits.max_nesting) {
            return self.fail(error.NestingTooDeep, self.token.offset, "values are nested too deeply", "");
        }
        const token = self.token;
        switch (token.tag) {
            .integer => {
                try self.advance();
                return self.integerValue(token);
            },
            .float => {
                try self.advance();
                return self.floatValue(token);
            },
            .string => {
                try self.advance();
                return .{ .string = try self.decode(token) };
            },
            .identifier => return self.wordValue(depth),
            .at => return self.referenceValue(),
            .left_bracket => return self.arrayValue(depth),
            .left_brace => {
                try self.advance();
                return .{ .object = try self.parseFields(depth) };
            },
            .right_brace, .right_bracket, .right_paren, .comma, .semicolon, .colon => {
                return self.fail(error.MissingValue, token.offset, "expected a value", token.text);
            },
            else => return self.unexpected("expected a value"),
        }
    }

    /// Reads `null`, `true`, `false`, an enum name, `some(value)` or a union variant `Name(payload)`.
    fn wordValue(self: *Parser, depth: u32) ParseError!ReflectValue {
        const word = self.token;
        try self.advance();
        if (std.mem.eql(u8, word.text, "null")) return .null;
        if (std.mem.eql(u8, word.text, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, word.text, "false")) return .{ .boolean = false };
        if (self.token.tag != .left_paren) return .{ .string = try self.scratch.dupe(u8, word.text) };

        try self.advance();
        if (std.mem.eql(u8, word.text, "some")) {
            const inner = try self.parseValue(depth + 1);
            _ = try self.expect(.right_paren, "expected ')' after the optional value");
            return .{ .optional = try self.box(inner) };
        }
        var payload: ?*ReflectValue = null;
        if (self.token.tag != .right_paren) payload = try self.box(try self.parseValue(depth + 1));
        _ = try self.expect(.right_paren, "expected ')' after the union payload");
        return .{ .tagged = .{ .tag = try self.scratch.dupe(u8, word.text), .value = payload } };
    }

    fn arrayValue(self: *Parser, depth: u32) ParseError!ReflectValue {
        try self.advance();
        var items: std.ArrayList(ReflectValue) = .empty;
        while (self.token.tag != .right_bracket) {
            try items.append(self.scratch, try self.parseValue(depth + 1));
            if (self.token.tag == .comma) {
                try self.advance();
            } else if (self.token.tag != .right_bracket) {
                return self.unexpected("expected ',' or ']' in the array");
            }
        }
        try self.advance();
        return .{ .array = try items.toOwnedSlice(self.scratch) };
    }

    /// Reads `@asset("uri")`. The URI is checked for syntax and recorded once as a dependency; the
    /// value is the plain URI string. `@entity` is rejected here because entity references are relations.
    fn referenceValue(self: *Parser) ParseError!ReflectValue {
        const at = self.token;
        try self.advance();
        if (self.token.tag != .identifier) return self.unexpected("expected 'asset' or 'entity' after '@'");
        const kind = self.token;
        if (isWord(kind, "entity")) {
            return self.fail(error.UnsupportedFeature, at.offset, "entity references are not allowed in component values; use a relation", kind.text);
        }
        if (!isWord(kind, "asset")) {
            return self.fail(error.UnknownKeyword, kind.offset, "expected 'asset' or 'entity' after '@'", kind.text);
        }
        try self.advance();
        _ = try self.expect(.left_paren, "expected '(' after '@asset'");
        const literal = self.token;
        if (literal.tag != .string) return self.unexpected("expected a quoted asset URI");
        const uri = try self.decode(literal);
        definition.AssetReference.init(uri).validate() catch {
            return self.fail(error.InvalidUri, literal.offset, "asset URI must look like scheme://path", literal.text);
        };
        try self.advance();
        _ = try self.expect(.right_paren, "expected ')' after the asset URI");
        if (!self.assets.contains(uri)) {
            try self.assets.put(self.scratch, uri, {});
            self.builder.assetDependency(uri) catch |err| {
                return self.fail(err, literal.offset, "asset dependency could not be recorded", literal.text);
            };
        }
        return .{ .string = uri };
    }

    fn resolveRelations(self: *Parser) ParseError!void {
        for (self.pending.items) |relation| {
            const target = self.entities.get(relation.target) orelse {
                return self.fail(error.UnknownNodeReference, relation.target_offset, "relation target names no entity of this scene", relation.target_text);
            };
            self.builder.relation(relation.source, relation.kind, target.ref, .{ .required = relation.required }) catch |err| {
                return self.fail(err, relation.kind_offset, "relation could not be added (duplicate or invalid)", relation.kind.name);
            };
        }
    }

    fn rejectReserved(self: *const Parser) ParseError!void {
        if (isWord(self.token, "include")) {
            return self.fail(error.UnsupportedFeature, self.token.offset, "'include' is reserved for template instancing (A06.5)", self.token.text);
        }
        if (isWord(self.token, "patch")) {
            return self.fail(error.UnsupportedFeature, self.token.offset, "'patch' is reserved for live patches (A06.5)", self.token.text);
        }
    }

    fn integerValue(self: *const Parser, token: Token) ParseError!ReflectValue {
        if (token.text[0] == '-') {
            const value = std.fmt.parseInt(i64, token.text, 10) catch {
                return self.fail(error.InvalidNumber, token.offset, "integer is out of range", token.text);
            };
            return .{ .signed = value };
        }
        const value = std.fmt.parseInt(u64, token.text, 10) catch {
            return self.fail(error.InvalidNumber, token.offset, "integer is out of range", token.text);
        };
        return .{ .unsigned = value };
    }

    fn floatValue(self: *const Parser, token: Token) ParseError!ReflectValue {
        const value = std.fmt.parseFloat(f64, token.text) catch {
            return self.fail(error.InvalidNumber, token.offset, "malformed number", token.text);
        };
        if (!std.math.isFinite(value)) return self.fail(error.InvalidNumber, token.offset, "number is out of range", token.text);
        return .{ .float = value };
    }

    fn decode(self: *Parser, token: Token) ParseError![]u8 {
        return lex.decodeString(self.scratch, token.text) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidEscape => self.fail(error.InvalidEscape, token.offset, "invalid escape sequence in string", token.text),
        };
    }

    fn box(self: *Parser, value: ReflectValue) ParseError!*ReflectValue {
        const slot = try self.scratch.create(ReflectValue);
        slot.* = value;
        return slot;
    }

    /// Consumes the current token if it has `tag`. Otherwise reports `message` at the current token.
    fn expect(self: *Parser, tag: Tag, message: []const u8) ParseError!Token {
        if (self.token.tag != tag) return self.unexpected(message);
        const token = self.token;
        try self.advance();
        return token;
    }

    fn advance(self: *Parser) ParseError!void {
        self.token = self.lexer.next() catch |err| {
            return self.fail(err, self.lexer.failure.offset, self.lexer.failure.message, "");
        };
    }

    fn unexpected(self: *const Parser, message: []const u8) ParseError {
        if (self.token.tag == .eof) return self.fail(error.SyntaxError, self.token.offset, "unexpected end of input", "");
        return self.fail(error.SyntaxError, self.token.offset, message, self.token.text);
    }

    fn subjectOffset(self: *const Parser, subject: []const u8) usize {
        if (self.entities.get(subject)) |entity| return entity.offset;
        return self.scene_offset;
    }

    /// Records the location and message in the diagnostic, when one was given, and returns `err`.
    fn fail(self: *const Parser, err: ParseError, offset: usize, message: []const u8, subject: []const u8) ParseError {
        if (self.diagnostic) |details| {
            const at = lineColumn(self.source, offset);
            details.* = .{
                .source_name = self.source_name,
                .line = at.line,
                .column = at.column,
                .message = message,
                .subject = subject,
            };
        }
        return err;
    }
};

fn isWord(token: Token, word: []const u8) bool {
    return token.tag == .identifier and std.mem.eql(u8, token.text, word);
}

/// Converts a byte offset into a 1-based line and column. Offsets past the end clamp to the end.
fn lineColumn(source: []const u8, offset: usize) Position {
    const end = @min(offset, source.len);
    var line: u32 = 1;
    var line_start: usize = 0;
    for (source[0..end], 0..) |byte, index| {
        if (byte == '\n') {
            line +|= 1;
            line_start = index + 1;
        }
    }
    const column = std.math.cast(u32, end - line_start + 1) orelse std.math.maxInt(u32);
    return .{ .line = line, .column = column };
}
