//! ZSN, the textual scene notation (A06.4): a hand-written lexer and recursive-descent parser that
//! turns one document into the canonical composition `Definition`, the same value `Builder.finish`
//! returns. Equal documents and equal Zig builds therefore have equal fingerprints.
//!
//! Grammar versions 1 and 2. `//` starts a comment that runs to the end of the line:
//! ```text
//! document    = "zsn" INTEGER ";" "scene" NAME [params] "{" scene_item* "}"
//! params      = "(" [param ("," param)* [","]] ")"          version 2
//! param       = NAME ":" NAME ["=" value]                     the type name is one of the scalar names below
//! scene_item  = entity | include | patch | unrelation         include, patch and unrelation: version 2
//! entity      = "entity" NODE_ID "{" member* "}"
//! member      = entity | include | component | relation     include: version 2, its roots become children
//! component   = TYPE "{" [field ("," field)* [","]] "}"
//! field       = NAME ":" value
//! relation    = "relation" ["required"] TYPE "->" "@entity" "(" NODE_ID ")" ";"
//! include     = "include" STRING "as" NAME ["(" [arg ("," arg)* [","]] ")"] ";"   version 2
//! arg         = NAME ":" value
//! patch       = "patch" NODE_PATH TYPE "{" [patch_field ("," patch_field)* [","]] "}"   version 2
//! patch_field = FIELD_PATH ":" value | "reset" FIELD_PATH
//! unrelation  = "unrelation" NODE_PATH TYPE "->" "@entity" "(" NODE_PATH ")" ";" version 2
//! FIELD_PATH  = NAME ("." NAME | "[" INTEGER "]")*        "." reaches a nested object field, "[n]" element n
//! NODE_PATH   = NODE_ID ("/" NODE_ID)*
//! TYPE        = NAME ("." NAME)+ ["@" INTEGER]            namespace.name with an optional version
//! NODE_ID     = NAME | STRING                             NAME is [A-Za-z_][A-Za-z0-9_]*
//! value       = "null" | "true" | "false" | NUMBER | STRING | NAME
//!             | NAME "(" [value] ")"                      union variant; "()" is a payload-less variant
//!             | "some" "(" value ")"                      present optional value
//!             | "[" [value ("," value)* [","]] "]"
//!             | "{" [field ("," field)* [","]] "}"
//!             | "@asset" "(" STRING ")"                   asset URI, recorded as an asset dependency
//!             | "$" NAME                                  version 2: a parameter of the scene
//! scalar type = "bool" | "string" | "u8" | "u16" | "u32" | "u64" | "i8" | "i16" | "i32" | "i64" | "f32" | "f64"
//! ```
//!
//! Rules:
//! - Values use the reflected form of the component schema. An optional field takes `null` or
//!   `some(value)`; a bare value for an optional field is rejected. An enum takes its bare name.
//!   Absent fields take their declared defaults, so the parsed definition is canonical and needs
//!   no `canonicalize` step before fingerprinting or lowering.
//! - A relation belongs to its source entity. Its target is a node id of the same scene and may be
//!   declared later in the document.
//! - Parameters: a parameter with a default may be omitted, and a parameter without one must be
//!   supplied by the include that instances the scene. A `$name` value takes the parameter's typed value,
//!   so the definition holds the resolved value, as if the scene were written with literals.
//!   A value that does not fit its parameter type fails with `TypeMismatch` at that value.
//! - Include: `include "path#Scene" as alias(...)` resolves `path` through `Options.resolver`, which
//!   returns the text of one document with one scene. The parser never reads files. The included
//!   nodes join this scene with ids `alias.local`. Its relations and asset dependencies come with it,
//!   and its own patches apply before the merge. A relation target may name an included node as
//!   `"alias.local"`. Included documents may include others; a cycle fails with `IncludeCycle`, and
//!   the diagnostic trace lists the include chain.
//! - Include placement: at the top level of the scene the included roots stay roots. Inside an entity
//!   (`entity guard { include ... }`) they become children of that entity, through the same `parent`
//!   link that a nested `entity` uses, so the hierarchy is the one the flattened text would have. The
//!   nodes keep their `alias.local` ids. Their nesting counts toward `max_nesting` from the depth of
//!   the enclosing entity, and an include that would nest deeper fails with `NestingTooDeep` at the
//!   include statement.
//! - Patch: `patch alias/local kind { path: value }` changes only the field that `path` names, inside
//!   an existing node and its component. The path `alias/local` names the node `alias.local`. A field
//!   path is a field name, then `.name` for a nested object field and `[n]` for an array element, as
//!   in `stats.damage: 5` and `items[2].count: 3`. Brackets are the only array syntax: `items.2` fails
//!   with `InvalidPatchPath`, and the path is parsed by `core/reflection/path.zig`, so its limits apply
//!   (512 bytes and 32 segments, else `LimitExceeded`). Optional values are transparent: `maybe.x`
//!   reaches the value inside `some(...)`, and a null optional has no such field. A path that names no
//!   field or element fails with `PropertyNotFound` at the start of the path. Patches apply in document
//!   order, so a patch sees only the nodes declared or included above it. The patched component is
//!   normalized and checked against the schema again, so a bad value fails with `InvalidComponentValue`.
//!   `reset path` restores the schema default for that field.
//! - `unrelation source Relation.Kind -> @entity(target);` removes one previously declared edge. Both
//!   endpoints may use slash-separated include aliases, which resolve to flattened dotted node ids.
//!   A missing endpoint fails with `UnknownNodeReference`; an absent edge fails with `RelationNotFound`.
//!   The operation is retained in `SourceDocument.relation_removals`.
//! - Reserved in version 1 and rejected with `error.UnsupportedFeature`: `include`, `patch`, `unrelation` and scene
//!   parameters. `$name` is a syntax error in version 1.
//! - Node ids and relation targets may be quoted when they contain characters outside NAME.
//! - The same `@asset` URI used several times in one scene is recorded as one dependency. A URI is a
//!   dependency only while a final value names it, so a patch that replaces the last use drops it.
//! - The parser never loads assets. URIs stay plain strings for the A05 resolver.
//!
//! The canonical writer, which prints a `Definition` in this grammar, lives in `zsn_writer.zig`.
//! It writes version 1, because a flattened definition needs no version 2 construct.
//!
//! Ownership: `parse` returns a `Definition` that owns its memory. The source, the optional diagnostic
//! and every text the resolver returned are borrowed for the duration of the call. The parser keeps
//! slices of those texts while it runs. A diagnostic also points into them, so the caller keeps them alive
//! while it reads the diagnostic. Every temporary allocation lives in one scratch arena, which the call frees
//! before it returns, so no path leaks, including failures at any allocation.

const std = @import("std");
const engine = @import("engine");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const builder_mod = @import("builder.zig");
const validate = @import("validate.zig");
const lex = @import("zsn_lexer.zig");

const ReflectValue = engine.ReflectValue;
const path_mod = engine.reflection.path;
const Builder = builder_mod.Builder;
const NodeRef = builder_mod.NodeRef;
const Definition = definition.Definition;
const TypeRef = definition.TypeRef;
const Token = lex.Token;
const Tag = lex.Tag;

/// The first grammar version: entities, components and relations only.
pub const version_1: u32 = 1;
/// The grammar version with scene parameters, `include`, `patch` and `$name` values.
pub const version_2: u32 = 2;
/// The newest grammar version this parser reads.
pub const supported_version: u32 = version_2;

/// Number of include references a diagnostic stores. Deeper references are counted but not stored.
pub const max_trace_frames: usize = 16;

/// Bounds on the work and the stack depth of one parse. Exceeding a bound fails with `LimitExceeded`
/// or `NestingTooDeep` and never overflows the stack.
pub const Limits = struct {
    /// Largest accepted document, in bytes. Applies to the top-level document and to every included one.
    max_source_bytes: usize = 1 << 20,
    /// Deepest accepted nesting of entities, arrays, objects and union or optional payloads.
    max_nesting: u32 = 64,
    /// Largest number of entities in one scene, after includes are merged.
    max_nodes: u32 = 1 << 14,
    /// Deepest chain of nested includes. The top-level document is depth 0, so `1` allows one level of
    /// includes. Exceeding it fails with `LimitExceeded`.
    max_include_depth: u32 = 8,
    /// Largest number of include statements that one parse expands, at any depth.
    max_includes: u32 = 256,
    /// Largest number of parameters that one scene declares.
    max_parameters: u32 = 64,
};

/// Failures of a resolver. The parser maps them to `IncludeNotFound` and `IncludeUnreadable`.
pub const ResolveError = error{
    /// No document has this reference.
    NotFound,
    /// The document exists but cannot be read.
    Unreadable,
};

/// Text and stable asset identity returned by an identity-aware resolver. `uri` identifies the document itself,
/// without a scene fragment; it is retained in `Definition.source_document.included_documents`.
/// Both slices are borrowed and must remain valid until the outermost parse returns. The parser copies
/// retained source data into the returned definition; empty URIs and URIs containing `#` are rejected.
pub const ResolvedDocument = struct {
    uri: []const u8,
    text: []const u8,
};

fn noLegacyResolver(_: ?*anyopaque, _: []const u8) ResolveError![]const u8 {
    return error.Unreadable;
}

/// Supplies the text of included documents. The parser calls `resolve` with the whole reference, such as
/// `project://scenes/enemy.zsn#Enemy`, and the resolver decides how to find the document. The parser
/// never performs IO itself.
pub const Resolver = struct {
    /// Passed to `resolve` unchanged.
    context: ?*anyopaque = null,
    /// Returns the ZSN text of the document named by `reference`. The text must stay valid until the
    /// top-level `parse` call returns, because the parser keeps slices of it.
    resolve: *const fn (context: ?*anyopaque, reference: []const u8) ResolveError![]const u8 = noLegacyResolver,
    /// Optional identity-aware resolver. When present, the parser uses this callback instead of `resolve` and
    /// records the returned canonical document URI in source provenance. Existing resolvers may omit it; their
    /// authored include path remains the fallback identity.
    resolve_document: ?*const fn (context: ?*anyopaque, reference: []const u8) ResolveError!ResolvedDocument = null,
};

/// Options of `parse`.
pub const Options = struct {
    /// Name shown in diagnostics, such as a file path. Borrowed; the default is "<memory>".
    source_name: []const u8 = "<memory>",
    /// Resource bounds for this parse.
    limits: Limits = .{},
    /// Supplies included documents. Null makes every `include` fail with `NoIncludeResolver`.
    resolver: ?Resolver = null,
};

/// Location and reason of a failed parse. `parse` fills it only when the caller passes one.
pub const ParseDiagnostic = struct {
    /// Name of the document where the failure is: `Options.source_name`, or the reference of the included
    /// document as written, without its quotes. Borrowed from the input texts.
    source_name: []const u8 = "",
    /// 1-based line of the failure, or 0 when the failure has no source location (out of memory).
    line: u32 = 0,
    /// 1-based column of the failure in bytes, or 0 when unknown.
    column: u32 = 0,
    /// Short English description. Points at static text, so it outlives the call.
    message: []const u8 = "",
    /// Offending token, node id or kind, as written. Borrowed from the input texts; empty when none applies.
    subject: []const u8 = "",
    /// Include references that led to the failure, outermost first, as written without quotes in the
    /// including documents. The last stored reference is the include whose document was being read when the
    /// failure happened, which for a bad argument is the include that passes it. Empty when the failure is in
    /// the top-level document before any include. A cycle lists the closing reference again as the last entry.
    trace: [max_trace_frames][]const u8 = @splat(""),
    /// Number of references in the include chain. It may exceed `trace.len`, and then only the outermost
    /// `trace.len` are stored.
    trace_len: u32 = 0,
    /// For `error.TypeMismatch`, the parameter type that the value does not fit, such as `f32`. Borrowed from
    /// the declaring document; empty for other failures.
    expected_type: []const u8 = "",
};

/// Every failure of `parse`: the lexer errors, the structural and catalog errors of `definition.Error`
/// (for example `UnknownComponentType`, `UnknownNodeReference` for a patch target, `PropertyNotFound` for a
/// patched field, or `RequiredRelationCycle`), and the errors below.
pub const ParseError = definition.Error || lex.LexError || error{
    /// A word is not part of the grammar where it appears, such as a misspelled `scene` or `entity`.
    UnknownKeyword,
    /// A field, array item or payload has no value before its separator or closing bracket.
    MissingValue,
    /// One component block, object or patch names the same field twice.
    DuplicateField,
    /// The `zsn` header names a version this parser does not read.
    UnsupportedVersion,
    /// The document uses a construct that its grammar version does not have, such as `include` in version 1.
    UnsupportedFeature,
    /// Entities, arrays, objects or payloads nest deeper than `Limits.max_nesting`.
    NestingTooDeep,
    /// The document, its entity count, its include depth or count, or its parameter count exceeds a `Limits` bound.
    LimitExceeded,
    /// A `$name` value or an include argument names no parameter of the scene.
    UnknownParameter,
    /// A parameter declares a type that is not one of the scalar names of the grammar.
    UnknownParameterType,
    /// Two parameters of one scene share a name, or one include gives the same argument twice.
    DuplicateParameter,
    /// A parameter has no default and the include that instances the scene does not supply it.
    MissingParameter,
    /// A default value or an include argument does not fit the declared parameter type.
    TypeMismatch,
    /// An include reference is not `"path#Scene"`, with a non-empty path and scene name.
    InvalidIncludeReference,
    /// Two includes of one scene use the same alias, so their ids would collide.
    DuplicateAlias,
    /// The included document does not define the scene named after `#`.
    UnknownScene,
    /// The resolver reports that the included document does not exist.
    IncludeNotFound,
    /// The resolver reports that the included document cannot be read.
    IncludeUnreadable,
    /// An `include` was parsed without a resolver in `Options`.
    NoIncludeResolver,
    /// A scene includes itself, directly or through other includes. The diagnostic trace lists the loop.
    IncludeCycle,
};

/// Parses one ZSN document into a canonical `Definition`. `catalog` decides which component and
/// relation kinds exist and how their values are normalized, exactly as it does for lowering.
/// Ownership: the caller owns the returned definition and calls `deinit`. `source`, the included texts
/// and `diagnostic` are only read or written during the call, except as the diagnostic docs describe.
/// Errors: every error in `ParseError`; `diagnostic` receives the location of the first failure when
/// it is not null.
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
    var session: Session = .{
        .scratch = scratch.allocator(),
        .allocator = allocator,
        .catalog = catalog,
        .limits = options.limits,
        .resolver = options.resolver,
        .diagnostic = diagnostic,
        .root_name = options.source_name,
        .root_source = source,
    };
    const root = try session.parseDocument(source, options.source_name, null, null);
    return session.build(root);
}

// ---------------------------------------------------------------------------------------------
// Draft model: what the parser builds before the Builder sees the scene.
// ---------------------------------------------------------------------------------------------

/// A component of a draft node. The value is normalized, so it equals what the builder stores.
const DraftComponent = struct {
    type_ref: TypeRef,
    value: ReflectValue,
};

/// An entity of a draft scene. `offset` locates diagnostics. Nodes that an include brings in carry the
/// offset of the include statement in the including document.
const DraftNode = struct {
    id: []const u8,
    parent: ?u32,
    offset: usize,
    components: std.ArrayList(DraftComponent) = .empty,
};

/// A relation whose endpoints are resolved to draft node indexes.
const DraftRelation = struct {
    kind: TypeRef,
    source: u32,
    target: u32,
    required: bool,
    offset: usize,
};

/// A scene after parsing and merging, before the builder sees it.
const Scene = struct {
    /// Scene name as written, borrowed from the document text.
    name: []const u8,
    /// Offset of the `scene` keyword, used for structural errors.
    offset: usize,
    nodes: std.ArrayList(DraftNode) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    relations: std.ArrayList(DraftRelation) = .empty,
    /// Source-level operations authored by this document. Expanded child documents keep their own lists;
    /// they are not merged into the caller's source provenance.
    source_includes: std.ArrayList(definition.SourceInclude) = .empty,
    source_patches: std.ArrayList(definition.SourcePatch) = .empty,
    source_relation_removals: std.ArrayList(definition.SourceRelationRemoval) = .empty,
    version: u32 = version_1,
    /// Every `@asset` URI of the scene, once each, in order of first appearance.
    uris: std.ArrayList([]const u8) = .empty,
    uri_seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Aliases of the includes of this scene.
    aliases: std.StringHashMapUnmanaged(void) = .empty,
    /// Deepest nesting level that the parser checked in this scene, counting merged includes at their
    /// place in this scene. An include placed inside an entity adds that entity's depth to it.
    depth: u32 = 0,
};

/// The entity that an include statement stands in, and its nesting depth. The included roots become its
/// children and sit one level deeper than it.
const Host = struct {
    node: u32,
    depth: u32,
};

/// One field path of a patch, as canonical text for `reflection/path.zig`, with the offset of its first token.
const PatchKey = struct {
    /// Canonical form that `reflection/path.zig` parses. Lives in the scratch arena, so diagnostics must not keep it.
    text: []const u8,
    /// The path as the source spells it. Borrowed from the source, so diagnostics may keep it.
    written: []const u8,
    offset: usize,
};

/// A relation whose target may not be declared yet. Resolved after the whole scene is read.
const PendingRelation = struct {
    source: u32,
    kind: TypeRef,
    kind_offset: usize,
    /// Decoded node id, used for lookup.
    target: []const u8,
    /// Source text of the target token, used in diagnostics.
    target_text: []const u8,
    target_offset: usize,
    required: bool,
};

/// Scalar type of a parameter.
const ParamKind = enum { boolean, unsigned, signed, float, text };

/// Type of a parameter. `bits` is 8, 16, 32 or 64 for integers and 32 or 64 for floats; it is 0 otherwise.
const ParamType = struct {
    kind: ParamKind,
    bits: u8 = 0,
};

/// Scalar type names of the grammar, mapped to their types.
const parameter_types = [_]struct { name: []const u8, kind: ParamType }{
    .{ .name = "bool", .kind = .{ .kind = .boolean } },
    .{ .name = "string", .kind = .{ .kind = .text } },
    .{ .name = "u8", .kind = .{ .kind = .unsigned, .bits = 8 } },
    .{ .name = "u16", .kind = .{ .kind = .unsigned, .bits = 16 } },
    .{ .name = "u32", .kind = .{ .kind = .unsigned, .bits = 32 } },
    .{ .name = "u64", .kind = .{ .kind = .unsigned, .bits = 64 } },
    .{ .name = "i8", .kind = .{ .kind = .signed, .bits = 8 } },
    .{ .name = "i16", .kind = .{ .kind = .signed, .bits = 16 } },
    .{ .name = "i32", .kind = .{ .kind = .signed, .bits = 32 } },
    .{ .name = "i64", .kind = .{ .kind = .signed, .bits = 64 } },
    .{ .name = "f32", .kind = .{ .kind = .float, .bits = 32 } },
    .{ .name = "f64", .kind = .{ .kind = .float, .bits = 64 } },
};

/// A parameter declared in the scene header.
const ParamDecl = struct {
    name: []const u8,
    offset: usize,
    kind: ParamType,
    /// Type name as written, reported as the expected type of a mismatch.
    type_name: []const u8,
    default: ?ReflectValue,
};

/// One `name: value` argument of an include, with the offset of its name in the including document.
const Argument = struct {
    name: []const u8,
    value: ReflectValue,
    offset: usize,
};

/// The include statement that instances a document. Its arguments come from `source`, the including
/// document, so argument errors are reported there.
const Call = struct {
    source_name: []const u8,
    source: []const u8,
    offset: usize,
    arguments: []const Argument,
};

/// One include being expanded. `reference` is decoded and lives in the scratch arena, so it matches
/// other references. `raw` is the text between the quotes as written, which borrows the input and is
/// what diagnostics show.
const IncludeFrame = struct {
    reference: []const u8,
    raw: []const u8,
};

/// State shared by the top-level document and every document it includes.
const Session = struct {
    /// Temporary memory of the whole parse. Every draft value lives here.
    scratch: std.mem.Allocator,
    /// Caller allocator, used for the returned definition only.
    allocator: std.mem.Allocator,
    catalog: *const binding.Catalog,
    limits: Limits,
    resolver: ?Resolver,
    diagnostic: ?*ParseDiagnostic,
    /// Name and text of the top-level document. Failures of `build` refer to it.
    root_name: []const u8,
    root_source: []const u8,
    /// Includes being expanded, outermost first. Drives the cycle check and the trace.
    stack: std.ArrayList(IncludeFrame) = .empty,
    /// Authored include documents resolved during this parse, in first-resolution order.
    resolved_documents: std.ArrayList(definition.ResolvedSourceDocument) = .empty,
    /// Include statements expanded so far in this parse.
    include_count: u32 = 0,

    /// Parses one document into a draft scene. `expected_scene` names the scene an include asks for,
    /// and `call` carries the arguments of that include.
    fn parseDocument(
        self: *Session,
        source: []const u8,
        source_name: []const u8,
        expected_scene: ?[]const u8,
        call: ?Call,
    ) ParseError!*Scene {
        if (source.len > self.limits.max_source_bytes) {
            return self.report(error.LimitExceeded, source_name, source, 0, "document is larger than the max_source_bytes limit", "");
        }
        var parser: Parser = .{
            .session = self,
            .source = source,
            .source_name = source_name,
            .lexer = .{ .source = source },
            .call = call,
        };
        return parser.run(expected_scene);
    }

    /// Records the location, message and include trace in the diagnostic, when one was given, and returns `err`.
    fn report(
        self: *const Session,
        err: ParseError,
        source_name: []const u8,
        source: []const u8,
        offset: usize,
        message: []const u8,
        subject: []const u8,
    ) ParseError {
        if (self.diagnostic) |details| {
            const at = lineColumn(source, offset);
            details.* = .{
                .source_name = source_name,
                .line = at.line,
                .column = at.column,
                .message = message,
                .subject = subject,
            };
            details.trace_len = std.math.cast(u32, self.stack.items.len) orelse std.math.maxInt(u32);
            for (self.stack.items, 0..) |frame, i| {
                if (i >= max_trace_frames) break;
                details.trace[i] = frame.raw;
            }
        }
        return err;
    }

    /// Reports a failure located in the top-level document.
    fn reportRoot(self: *const Session, err: ParseError, offset: usize, message: []const u8, subject: []const u8) ParseError {
        return self.report(err, self.root_name, self.root_source, offset, message, subject);
    }

    /// Hands the draft scene to the builder, which checks it and returns the canonical definition. Every
    /// node, component and relation is already validated, so a builder failure only means a structural
    /// rule (such as a required cycle) was broken. Its location is the top-level scene.
    fn build(self: *Session, root: *const Scene) ParseError!Definition {
        var builder = try Builder.init(self.allocator, root.name);
        defer builder.deinit();

        const refs = try self.scratch.alloc(NodeRef, root.nodes.items.len);
        for (root.nodes.items, 0..) |node, i| {
            // Parents always come before their children in the draft, so `refs[parent]` is set.
            const parent: ?NodeRef = if (node.parent) |p| refs[p] else null;
            refs[i] = builder.entity(node.id, parent) catch |err| {
                return self.reportRoot(err, node.offset, "entity could not be added", "");
            };
            for (node.components.items) |component| {
                builder.componentFromValue(refs[i], self.catalog, component.type_ref, &component.value) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return self.reportRoot(err, node.offset, "component value could not be stored", component.type_ref.name),
                };
            }
        }

        for (root.relations.items) |relation| {
            builder.relation(refs[relation.source], relation.kind, refs[relation.target], .{ .required = relation.required }) catch |err| {
                return self.reportRoot(err, relation.offset, "relation could not be added (duplicate or invalid)", relation.kind.name);
            };
        }

        // A dependency counts only while a final value names its URI, so a patch that replaced the last use drops it.
        var named: std.StringHashMapUnmanaged(void) = .empty;
        for (root.nodes.items) |node| {
            for (node.components.items) |component| try collectStrings(self.scratch, &component.value, &named);
        }
        for (root.uris.items) |uri| {
            if (!named.contains(uri)) continue;
            builder.assetDependency(uri) catch |err| {
                return self.reportRoot(err, root.offset, "asset dependency could not be recorded", uri);
            };
        }

        var built = builder.finish() catch |err| {
            return self.reportRoot(err, root.offset, "scene failed structural checks", "");
        };
        errdefer built.deinit();

        var detail: validate.Diagnostic = .{};
        validate.checkDefinition(self.scratch, built.structure(), self.catalog, &detail) catch |err| {
            return self.reportRoot(err, subjectOffset(root, detail.subject), "scene failed catalog checks", "");
        };
        built.source_document = try copySourceDocument(built.arena.allocator(), self.root_source, root, self.resolved_documents.items);
        return built;
    }
};

fn copySourceDocument(
    allocator: std.mem.Allocator,
    source: []const u8,
    scene: *const Scene,
    resolved_documents: []const definition.ResolvedSourceDocument,
) ParseError!definition.SourceDocument {
    const included_documents = try allocator.alloc(definition.ResolvedSourceDocument, resolved_documents.len);
    for (resolved_documents, included_documents) |resolved, *copy| {
        copy.* = .{ .uri = try allocator.dupe(u8, resolved.uri), .text = try allocator.dupe(u8, resolved.text) };
    }
    const includes = try allocator.alloc(definition.SourceInclude, scene.source_includes.items.len);
    for (scene.source_includes.items, includes) |include, *copy| {
        const arguments = try allocator.alloc(definition.SourceArgument, include.arguments.len);
        for (include.arguments, arguments) |argument, *argument_copy| {
            argument_copy.* = .{
                .name = try allocator.dupe(u8, argument.name),
                .value = try cloneSourceValue(allocator, &argument.value),
            };
        }
        copy.* = .{
            .reference = try allocator.dupe(u8, include.reference),
            .alias = try allocator.dupe(u8, include.alias),
            .parent = if (include.parent) |parent| try allocator.dupe(u8, parent) else null,
            .arguments = arguments,
        };
    }

    const patches = try allocator.alloc(definition.SourcePatch, scene.source_patches.items.len);
    for (scene.source_patches.items, patches) |patch, *copy| {
        const sets = try allocator.alloc(definition.SourcePatchSet, patch.sets.len);
        for (patch.sets, sets) |set, *set_copy| {
            set_copy.* = .{ .path = try allocator.dupe(u8, set.path), .value = try cloneSourceValue(allocator, &set.value), .reset = set.reset };
        }
        copy.* = .{
            .target = try allocator.dupe(u8, patch.target),
            .component = .{
                .namespace = try allocator.dupe(u8, patch.component.namespace),
                .name = try allocator.dupe(u8, patch.component.name),
                .version = patch.component.version,
            },
            .operation = patch.operation,
            .sets = sets,
        };
    }
    const relation_removals = try allocator.alloc(definition.SourceRelationRemoval, scene.source_relation_removals.items.len);
    for (scene.source_relation_removals.items, relation_removals) |removal, *copy| {
        copy.* = .{
            .source = try allocator.dupe(u8, removal.source),
            .relation = .{
                .namespace = try allocator.dupe(u8, removal.relation.namespace),
                .name = try allocator.dupe(u8, removal.relation.name),
                .version = removal.relation.version,
            },
            .target = try allocator.dupe(u8, removal.target),
        };
    }
    return .{
        .version = scene.version,
        .text = try allocator.dupe(u8, source),
        .included_documents = included_documents,
        .includes = includes,
        .patches = patches,
        .relation_removals = relation_removals,
    };
}

fn cloneSourceValue(allocator: std.mem.Allocator, value: *const ReflectValue) ParseError!ReflectValue {
    return value.clone(allocator) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidComponentValue,
    };
}

/// Adds every string inside `value` to `out`. The keys borrow from `value`, which the scene keeps alive.
fn collectStrings(allocator: std.mem.Allocator, value: *const ReflectValue, out: *std.StringHashMapUnmanaged(void)) ParseError!void {
    switch (value.*) {
        .string => |text| try out.put(allocator, text, {}),
        .array => |items| {
            for (items) |*item| try collectStrings(allocator, item, out);
        },
        .object => |fields| {
            for (fields) |*field| try collectStrings(allocator, &field.value, out);
        },
        .optional => |maybe| {
            if (maybe) |inner| try collectStrings(allocator, inner, out);
        },
        .tagged => |tagged| {
            if (tagged.value) |inner| try collectStrings(allocator, inner, out);
        },
        else => {},
    }
}

/// Offset of the node that `subject` names, or of the scene when `subject` names no node.
fn subjectOffset(root: *const Scene, subject: []const u8) usize {
    if (root.index.get(subject)) |index| return root.nodes.items[index].offset;
    return root.offset;
}

// ---------------------------------------------------------------------------------------------
// Parser: one document.
// ---------------------------------------------------------------------------------------------

/// Recursive-descent parser state for one document. Every temporary value lives in the session's scratch arena.
const Parser = struct {
    session: *Session,
    source: []const u8,
    source_name: []const u8,
    lexer: lex.Lexer,
    token: Token = .{ .tag = .eof, .offset = 0, .text = "" },
    version: u32 = version_1,
    /// The scene of this document. Set by `run` once the header is read.
    scene: *Scene = undefined,
    /// Parameters in declaration order, before the include arguments are bound.
    declared: std.ArrayList(ParamDecl) = .empty,
    /// Bound parameter values, visible to `$name` values of the body.
    params: std.StringHashMapUnmanaged(ReflectValue) = .empty,
    pending: std.ArrayList(PendingRelation) = .empty,
    /// The include that instances this document, or null for the top-level document.
    call: ?Call = null,

    fn scratch(self: *const Parser) std.mem.Allocator {
        return self.session.scratch;
    }

    fn run(self: *Parser, expected_scene: ?[]const u8) ParseError!*Scene {
        try self.advance();

        if (!isWord(self.token, "zsn")) {
            return self.fail(error.SyntaxError, self.token.offset, "document must start with 'zsn <version>;'", self.token.text);
        }
        try self.advance();
        if (self.token.tag != .integer) return self.unexpected("expected the ZSN version number");
        const version_token = self.token;
        const version = std.fmt.parseInt(u32, version_token.text, 10) catch 0;
        if (version != version_1 and version != version_2) {
            return self.fail(error.UnsupportedVersion, version_token.offset, "unsupported ZSN version", version_token.text);
        }
        self.version = version;
        try self.advance();
        _ = try self.expect(.semicolon, "expected ';' after the version");

        if (!isWord(self.token, "scene")) {
            if (self.token.tag == .identifier) {
                return self.fail(error.UnknownKeyword, self.token.offset, "expected the 'scene' keyword", self.token.text);
            }
            return self.unexpected("expected the 'scene' keyword");
        }
        const scene_offset = self.token.offset;
        try self.advance();
        if (self.token.tag != .identifier) return self.unexpected("expected a scene name");
        const name_token = self.token;
        try self.advance();
        if (expected_scene) |wanted| {
            if (!std.mem.eql(u8, wanted, name_token.text)) {
                return self.fail(error.UnknownScene, name_token.offset, "the included document defines a different scene", name_token.text);
            }
        }
        self.scene = try self.scratch().create(Scene);
        self.scene.* = .{ .name = name_token.text, .offset = scene_offset };
        self.scene.version = version;

        if (self.token.tag == .left_paren) {
            try self.requireVersion2();
            try self.parseParameters();
        }
        _ = try self.expect(.left_brace, "expected '{' after the scene name");
        try self.bindParameters();

        while (self.token.tag != .right_brace) {
            if (self.token.tag != .identifier) return self.unexpected("expected 'entity', 'include', 'patch' or 'unrelation' inside the scene");
            if (isWord(self.token, "entity")) {
                try self.advance();
                try self.parseEntity(null, 1);
            } else if (isWord(self.token, "include")) {
                try self.requireVersion2();
                try self.parseInclude(null);
            } else if (isWord(self.token, "patch")) {
                try self.requireVersion2();
                try self.parsePatch();
            } else if (isWord(self.token, "unrelation")) {
                try self.requireVersion2();
                try self.parseRelationRemoval();
            } else {
                return self.fail(error.UnknownKeyword, self.token.offset, "expected 'entity', 'include', 'patch' or 'unrelation' inside the scene", self.token.text);
            }
        }
        try self.advance();
        if (self.token.tag != .eof) return self.unexpected("unexpected text after the scene");

        try self.resolveRelations();
        return self.scene;
    }

    fn parseEntity(self: *Parser, parent: ?u32, depth: u32) ParseError!void {
        if (depth > self.session.limits.max_nesting) {
            return self.fail(error.NestingTooDeep, self.token.offset, "entities are nested too deeply", "");
        }
        self.scene.depth = @max(self.scene.depth, depth);
        const id_token = self.token;
        const id: []const u8 = switch (id_token.tag) {
            .identifier => id_token.text,
            .string => try self.decode(id_token),
            else => return self.unexpected("expected a node id after 'entity'"),
        };
        if (!definition.isValidNodeId(id)) {
            return self.fail(error.InvalidNodeId, id_token.offset, "node id allows letters, digits, '_', '-' and '.' (max 128 bytes)", id_token.text);
        }
        if (self.scene.index.contains(id)) {
            return self.fail(error.DuplicateNodeId, id_token.offset, "node id is already used in this scene", id_token.text);
        }
        if (self.scene.nodes.items.len >= self.session.limits.max_nodes) {
            return self.fail(error.LimitExceeded, id_token.offset, "scene has more entities than the max_nodes limit", id_token.text);
        }
        try self.advance();
        _ = try self.expect(.left_brace, "expected '{' after the entity id");

        const index: u32 = @intCast(self.scene.nodes.items.len);
        try self.scene.nodes.append(self.scratch(), .{ .id = id, .parent = parent, .offset = id_token.offset });
        try self.scene.index.put(self.scratch(), id, index);

        try self.parseMembers(index, depth);
        _ = try self.expect(.right_brace, "expected '}' to close the entity");
    }

    fn parseMembers(self: *Parser, node: u32, depth: u32) ParseError!void {
        while (self.token.tag != .right_brace) {
            if (self.token.tag != .identifier) return self.unexpected("expected a component, relation, include or entity");
            if (isWord(self.token, "include")) {
                try self.requireVersion2();
                try self.parseInclude(.{ .node = node, .depth = depth });
                continue;
            }
            try self.rejectPatchInEntity();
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

    fn parseComponent(self: *Parser, node: u32, depth: u32) ParseError!void {
        if (depth > self.session.limits.max_nesting) {
            return self.fail(error.NestingTooDeep, self.token.offset, "components are nested too deeply", "");
        }
        self.scene.depth = @max(self.scene.depth, depth);
        const first = self.token;
        try self.advance();
        if (self.token.tag != .dot and self.token.tag != .at and self.token.tag != .left_brace) {
            return self.fail(error.UnknownKeyword, first.offset, "unknown keyword; a component needs a namespace, as in 'game.Health { ... }'", first.text);
        }
        const type_ref = try self.parseTypeRef(first);
        const bound = self.session.catalog.component(type_ref) orelse {
            return self.fail(error.UnknownComponentType, first.offset, "component type is not registered in the catalog", type_ref.name);
        };
        _ = try self.expect(.left_brace, "expected '{' after the component type");
        const fields = try self.parseFields(depth);
        const value: ReflectValue = .{ .object = fields };

        for (self.scene.nodes.items[node].components.items) |existing| {
            if (existing.type_ref.eql(type_ref)) {
                return self.fail(error.DuplicateComponent, first.offset, "node already has a component of this type", type_ref.name);
            }
        }
        const normalized = bound.normalize(self.scratch(), &value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail(error.InvalidComponentValue, first.offset, "component value does not match its schema (unknown or missing field, wrong type, or out of range)", type_ref.name),
        };
        try self.scene.nodes.items[node].components.append(self.scratch(), .{ .type_ref = type_ref, .value = normalized });
    }

    fn parseRelation(self: *Parser, source: u32) ParseError!void {
        var required = false;
        if (isWord(self.token, "required")) {
            required = true;
            try self.advance();
        }
        const first = self.token;
        if (first.tag != .identifier) return self.unexpected("expected a relation kind");
        try self.advance();
        const kind = try self.parseTypeRef(first);
        if (self.session.catalog.relation(kind) == null) {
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
        try self.pending.append(self.scratch(), .{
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
            try seen.put(self.scratch(), name.text, {});
            try self.advance();
            _ = try self.expect(.colon, "expected ':' after the field name");
            const value = try self.parseValue(depth + 1);
            try fields.append(self.scratch(), .{ .name = try self.scratch().dupe(u8, name.text), .value = value });
            if (self.token.tag == .comma) {
                try self.advance();
            } else if (self.token.tag != .right_brace) {
                return self.unexpected("expected ',' or '}' after the field value");
            }
        }
        try self.advance();
        return fields.toOwnedSlice(self.scratch());
    }

    fn parseValue(self: *Parser, depth: u32) ParseError!ReflectValue {
        if (depth > self.session.limits.max_nesting) {
            return self.fail(error.NestingTooDeep, self.token.offset, "values are nested too deeply", "");
        }
        self.scene.depth = @max(self.scene.depth, depth);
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
            .dollar => {
                if (self.version < version_2) return self.unexpected("expected a value");
                try self.advance();
                if (self.token.tag != .identifier) return self.unexpected("expected a parameter name after '$'");
                const name = self.token;
                try self.advance();
                return self.params.get(name.text) orelse {
                    return self.fail(error.UnknownParameter, token.offset, "the scene declares no parameter with this name", name.text);
                };
            },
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
        if (self.token.tag != .left_paren) return .{ .string = try self.scratch().dupe(u8, word.text) };

        try self.advance();
        if (std.mem.eql(u8, word.text, "some")) {
            const inner = try self.parseValue(depth + 1);
            _ = try self.expect(.right_paren, "expected ')' after the optional value");
            return .{ .optional = try self.box(inner) };
        }
        var payload: ?*ReflectValue = null;
        if (self.token.tag != .right_paren) payload = try self.box(try self.parseValue(depth + 1));
        _ = try self.expect(.right_paren, "expected ')' after the union payload");
        return .{ .tagged = .{ .tag = try self.scratch().dupe(u8, word.text), .value = payload } };
    }

    fn arrayValue(self: *Parser, depth: u32) ParseError!ReflectValue {
        try self.advance();
        var items: std.ArrayList(ReflectValue) = .empty;
        while (self.token.tag != .right_bracket) {
            try items.append(self.scratch(), try self.parseValue(depth + 1));
            if (self.token.tag == .comma) {
                try self.advance();
            } else if (self.token.tag != .right_bracket) {
                return self.unexpected("expected ',' or ']' in the array");
            }
        }
        try self.advance();
        return .{ .array = try items.toOwnedSlice(self.scratch()) };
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
        try self.recordUri(uri);
        return .{ .string = uri };
    }

    /// Records `uri` as a dependency of the scene, once.
    fn recordUri(self: *Parser, uri: []const u8) ParseError!void {
        if (self.scene.uri_seen.contains(uri)) return;
        try self.scene.uri_seen.put(self.scratch(), uri, {});
        try self.scene.uris.append(self.scratch(), uri);
    }

    /// Resolves every pending relation target to a node of the scene and records the edges.
    fn resolveRelations(self: *Parser) ParseError!void {
        for (self.pending.items) |relation| {
            const target = self.scene.index.get(relation.target) orelse {
                return self.fail(error.UnknownNodeReference, relation.target_offset, "relation target names no entity of this scene", relation.target_text);
            };
            try self.scene.relations.append(self.scratch(), .{
                .kind = relation.kind,
                .source = relation.source,
                .target = target,
                .required = relation.required,
                .offset = relation.kind_offset,
            });
        }
    }

    /// Rejects `patch` inside an entity. Version 1 has no patch, and version 2 allows it only at the top level
    /// of a scene. `include` inside an entity is read by `parseMembers` before this check.
    fn rejectPatchInEntity(self: *const Parser) ParseError!void {
        if (!isWord(self.token, "patch")) return;
        if (self.version < version_2) {
            return self.fail(error.UnsupportedFeature, self.token.offset, "'patch' needs grammar version 2 (zsn 2;)", self.token.text);
        }
        return self.fail(error.UnknownKeyword, self.token.offset, "'patch' is only allowed at the top level of a scene", self.token.text);
    }

    fn requireVersion2(self: *const Parser) ParseError!void {
        if (self.version < version_2) {
            return self.fail(error.UnsupportedFeature, self.token.offset, "this construct needs grammar version 2 (zsn 2;)", self.token.text);
        }
    }

    /// Reads `(name: type = default, ...)`. The parameter list is consumed up to and including `)`.
    fn parseParameters(self: *Parser) ParseError!void {
        try self.advance();
        while (self.token.tag != .right_paren) {
            const name = self.token;
            if (name.tag != .identifier) return self.unexpected("expected a parameter name");
            for (self.declared.items) |existing| {
                if (std.mem.eql(u8, existing.name, name.text)) {
                    return self.fail(error.DuplicateParameter, name.offset, "parameter is declared more than once", name.text);
                }
            }
            if (self.declared.items.len >= self.session.limits.max_parameters) {
                return self.fail(error.LimitExceeded, name.offset, "scene declares more parameters than the max_parameters limit", name.text);
            }
            try self.advance();
            _ = try self.expect(.colon, "expected ':' after the parameter name");

            const type_token = self.token;
            if (type_token.tag != .identifier) return self.unexpected("expected a parameter type");
            const kind = parameterType(type_token.text) orelse {
                return self.fail(error.UnknownParameterType, type_token.offset, "parameter type must be bool, string, u8 to u64, i8 to i64, f32 or f64", type_token.text);
            };
            try self.advance();

            var default: ?ReflectValue = null;
            if (self.token.tag == .equals) {
                try self.advance();
                const default_token = self.token;
                const value = try self.parseValue(1);
                default = coerce(value, kind) orelse {
                    return self.typeMismatch(default_token.offset, "default value does not match the parameter type", default_token.text, type_token.text);
                };
            }
            try self.declared.append(self.scratch(), .{ .name = name.text, .offset = name.offset, .kind = kind, .type_name = type_token.text, .default = default });

            if (self.token.tag == .comma) {
                try self.advance();
            } else if (self.token.tag != .right_paren) {
                return self.unexpected("expected ',' or ')' after the parameter");
            }
        }
        try self.advance();
    }

    /// Binds the arguments of the including statement, then the defaults, to the declared parameters.
    /// Argument errors are located in the including document. Runs after the header and before the body.
    fn bindParameters(self: *Parser) ParseError!void {
        const arguments: []const Argument = if (self.call) |call| call.arguments else &.{};
        for (arguments, 0..) |argument, i| {
            if (self.findDeclaration(argument.name) == null) {
                return self.failAtCall(error.UnknownParameter, argument.offset, "the included scene declares no parameter with this name", argument.name);
            }
            for (arguments[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.name, argument.name)) {
                    return self.failAtCall(error.DuplicateParameter, argument.offset, "argument is given more than once", argument.name);
                }
            }
        }

        for (self.declared.items) |declaration| {
            var bound: ?ReflectValue = null;
            for (arguments) |argument| {
                if (!std.mem.eql(u8, argument.name, declaration.name)) continue;
                bound = coerce(argument.value, declaration.kind) orelse {
                    return self.typeMismatch(argument.offset, "argument does not match the parameter type", argument.name, declaration.type_name);
                };
                break;
            }
            if (bound == null) bound = declaration.default;
            const value = bound orelse return self.missingParameter(declaration);
            try self.params.put(self.scratch(), declaration.name, value);
        }
    }

    fn findDeclaration(self: *const Parser, name: []const u8) ?ParamDecl {
        for (self.declared.items) |declaration| {
            if (std.mem.eql(u8, declaration.name, name)) return declaration;
        }
        return null;
    }

    /// Reports a value that does not fit a parameter type, naming the expected type in the diagnostic.
    fn typeMismatch(self: *const Parser, offset: usize, message: []const u8, subject: []const u8, type_name: []const u8) ParseError {
        const err = self.failAtCall(error.TypeMismatch, offset, message, subject);
        if (self.session.diagnostic) |details| details.expected_type = type_name;
        return err;
    }

    fn missingParameter(self: *const Parser, declaration: ParamDecl) ParseError {
        const message = "parameter has no default and the include does not supply it";
        if (self.call) |call| {
            return self.session.report(error.MissingParameter, call.source_name, call.source, call.offset, message, declaration.name);
        }
        return self.fail(error.MissingParameter, declaration.offset, message, declaration.name);
    }

    /// Reads `include "path#Scene" as alias(args);`, expands the named scene and merges it into this scene.
    /// `host` is the entity the statement stands in, or null at the top level of the scene.
    fn parseInclude(self: *Parser, host: ?Host) ParseError!void {
        const statement = self.token.offset;
        try self.advance();
        if (self.token.tag != .string) return self.unexpected("expected a quoted reference such as \"path#Scene\"");
        const reference_token = self.token;
        const reference = try self.decode(reference_token);
        // The text between the quotes, as written. It borrows the input, so diagnostics may keep it.
        const raw = reference_token.text[1 .. reference_token.text.len - 1];
        const hash = std.mem.lastIndexOfScalar(u8, reference, '#');
        const hash_at = hash orelse {
            return self.fail(error.InvalidIncludeReference, reference_token.offset, "include reference must name a scene after '#', as in \"path#Scene\"", raw);
        };
        if (hash_at == 0 or hash_at + 1 == reference.len) {
            return self.fail(error.InvalidIncludeReference, reference_token.offset, "include reference must name a scene after '#', as in \"path#Scene\"", raw);
        }
        const scene_name = reference[hash_at + 1 ..];
        try self.advance();

        if (!isWord(self.token, "as")) return self.unexpected("expected 'as' after the include reference");
        try self.advance();
        if (self.token.tag != .identifier) return self.unexpected("expected an alias after 'as'");
        const alias_token = self.token;
        try self.advance();

        var arguments: std.ArrayList(Argument) = .empty;
        if (self.token.tag == .left_paren) {
            try self.advance();
            while (self.token.tag != .right_paren) {
                const name = self.token;
                if (name.tag != .identifier) return self.unexpected("expected a parameter name");
                try self.advance();
                _ = try self.expect(.colon, "expected ':' after the parameter name");
                const value = try self.parseValue(1);
                try arguments.append(self.scratch(), .{ .name = name.text, .value = value, .offset = name.offset });
                if (self.token.tag == .comma) {
                    try self.advance();
                } else if (self.token.tag != .right_paren) {
                    return self.unexpected("expected ',' or ')' after the argument");
                }
            }
            try self.advance();
        }
        _ = try self.expect(.semicolon, "expected ';' after the include");

        const session = self.session;
        session.include_count += 1;
        if (session.include_count > session.limits.max_includes) {
            return self.fail(error.LimitExceeded, statement, "document expands more includes than the max_includes limit", reference);
        }
        if (self.scene.aliases.contains(alias_token.text)) {
            return self.fail(error.DuplicateAlias, alias_token.offset, "two includes of this scene use the same alias", alias_token.text);
        }
        try self.scene.aliases.put(self.scratch(), alias_token.text, {});

        for (session.stack.items) |frame| {
            if (!std.mem.eql(u8, frame.reference, reference)) continue;
            try session.stack.append(self.scratch(), .{ .reference = reference, .raw = raw });
            return self.fail(error.IncludeCycle, reference_token.offset, "this scene includes itself through its includes", raw);
        }
        if (session.stack.items.len >= session.limits.max_include_depth) {
            return self.fail(error.LimitExceeded, reference_token.offset, "includes nest deeper than the max_include_depth limit", raw);
        }
        const resolver = session.resolver orelse {
            return self.fail(error.NoIncludeResolver, reference_token.offset, "no include resolver was supplied to parse this document", raw);
        };
        const resolved_document: ResolvedDocument = if (resolver.resolve_document) |resolve_document|
            resolve_document(resolver.context, reference) catch |err| {
                const mapped: ParseError = switch (err) {
                    error.NotFound => error.IncludeNotFound,
                    error.Unreadable => error.IncludeUnreadable,
                };
                return self.fail(mapped, reference_token.offset, "the include resolver could not provide the referenced document", raw);
            }
        else
            .{
                .uri = reference[0..hash_at],
                .text = resolver.resolve(resolver.context, reference) catch |err| {
                    const mapped: ParseError = switch (err) {
                        error.NotFound => error.IncludeNotFound,
                        error.Unreadable => error.IncludeUnreadable,
                    };
                    return self.fail(mapped, reference_token.offset, "the include resolver could not provide the referenced document", raw);
                },
            };

        if (resolved_document.uri.len == 0 or std.mem.indexOfScalar(u8, resolved_document.uri, '#') != null) {
            return self.fail(error.IncludeUnreadable, reference_token.offset, "the include resolver returned an invalid document identity", raw);
        }
        const text = resolved_document.text;

        // Retain the authored document separately from the flattened runtime scene. Multiple scene fragments
        // in one file share a single source-bundle entry; include calls and aliases remain in SourceDocument.includes.
        const document_uri = resolved_document.uri;
        var already_recorded = false;
        for (session.resolved_documents.items) |resolved| {
            if (std.mem.eql(u8, resolved.uri, document_uri)) {
                already_recorded = true;
                break;
            }
        }
        if (!already_recorded) try session.resolved_documents.append(self.scratch(), .{ .uri = document_uri, .text = text });

        try session.stack.append(self.scratch(), .{ .reference = reference, .raw = raw });
        const included = try session.parseDocument(text, raw, scene_name, .{
            .source_name = self.source_name,
            .source = self.source,
            .offset = statement,
            .arguments = arguments.items,
        });
        _ = session.stack.pop();
        try self.merge(included, alias_token.text, statement, host);
        const source_arguments = try self.scratch().alloc(definition.SourceArgument, arguments.items.len);
        for (arguments.items, source_arguments) |argument, *source_argument| {
            source_argument.* = .{ .name = argument.name, .value = argument.value };
        }
        try self.scene.source_includes.append(self.scratch(), .{
            .reference = reference,
            .alias = alias_token.text,
            .parent = if (host) |entity| self.scene.nodes.items[entity.node].id else null,
            .arguments = source_arguments,
        });
    }

    /// Adds the nodes, relations and dependencies of an expanded scene under the alias `alias`. At the top level
    /// the included roots stay roots; inside `host` they become children of that entity. Every merged node reports
    /// at the include statement `offset`.
    fn merge(self: *Parser, included: *const Scene, alias: []const u8, offset: usize, host: ?Host) ParseError!void {
        const scene = self.scene;
        const scratch_allocator = self.scratch();
        if (scene.nodes.items.len + included.nodes.items.len > self.session.limits.max_nodes) {
            return self.fail(error.LimitExceeded, offset, "scene has more entities than the max_nodes limit", alias);
        }
        // The included document was checked from depth 1 at its roots. Inside `host` every level sits deeper by
        // the host's depth, so the deepest level must still fit the limit.
        const shift: u32 = if (host) |entity| entity.depth else 0;
        const deepest = shift +| included.depth;
        if (deepest > self.session.limits.max_nesting) {
            return self.fail(error.NestingTooDeep, offset, "included entities would nest deeper than the max_nesting limit", alias);
        }
        scene.depth = @max(scene.depth, deepest);
        const base: u32 = @intCast(scene.nodes.items.len);
        for (included.nodes.items, 0..) |node, local| {
            const id = try std.fmt.allocPrint(scratch_allocator, "{s}.{s}", .{ alias, node.id });
            if (!definition.isValidNodeId(id)) {
                return self.fail(error.InvalidNodeId, offset, "included node id is not a valid node id (max 128 bytes)", node.id);
            }
            if (scene.index.contains(id)) {
                return self.fail(error.DuplicateNodeId, offset, "included node id is already used in this scene", node.id);
            }
            var components: std.ArrayList(DraftComponent) = .empty;
            try components.appendSlice(scratch_allocator, node.components.items);
            const parent: ?u32 = if (node.parent) |p| base + p else if (host) |entity| entity.node else null;
            const index: u32 = base + @as(u32, @intCast(local));
            try scene.nodes.append(scratch_allocator, .{ .id = id, .parent = parent, .offset = offset, .components = components });
            try scene.index.put(scratch_allocator, id, index);
        }
        for (included.relations.items) |relation| {
            try scene.relations.append(scratch_allocator, .{
                .kind = relation.kind,
                .source = base + relation.source,
                .target = base + relation.target,
                .required = relation.required,
                .offset = offset,
            });
        }
        for (included.uris.items) |uri| try self.recordUri(uri);
    }

    /// Reads `patch alias/local kind { field: value, ... }` and applies it to the draft in place.
    fn parsePatch(self: *Parser) ParseError!void {
        try self.advance();
        const path_start = self.token;
        var path: std.ArrayList(u8) = .empty;
        var path_end = try self.appendPathSegment(&path, false);
        while (self.token.tag == .slash) {
            try self.advance();
            path_end = try self.appendPathSegment(&path, true);
        }
        const node_index = self.scene.index.get(path.items) orelse {
            const as_written = self.source[path_start.offset..path_end];
            return self.fail(error.UnknownNodeReference, path_start.offset, "patch target names no node of this scene", as_written);
        };

        if (isWord(self.token, "remove")) {
            const remove_offset = self.token.offset;
            try self.advance();
            if (self.token.tag != .identifier) return self.unexpected("expected a component type after 'remove'");
            const first = self.token;
            try self.advance();
            const type_ref = try self.parseTypeRef(first);
            _ = try self.expect(.semicolon, "expected ';' after the remove-component patch");
            const components = &self.scene.nodes.items[node_index].components;
            const component_index = findComponent(components.items, type_ref) orelse {
                return self.fail(error.ComponentNotFound, remove_offset, "node has no component of this type to remove", type_ref.name);
            };
            _ = components.orderedRemove(component_index);
            try self.scene.source_patches.append(self.scratch(), .{
                .target = try self.scratch().dupe(u8, self.source[path_start.offset..path_end]),
                .component = type_ref,
                .operation = .remove_component,
            });
            return;
        }

        if (self.token.tag != .identifier) return self.unexpected("expected a component type after the patch target");
        const first = self.token;
        try self.advance();
        const type_ref = try self.parseTypeRef(first);
        const component_index = findComponent(self.scene.nodes.items[node_index].components.items, type_ref) orelse {
            return self.fail(error.ComponentNotFound, first.offset, "node has no component of this type to patch", type_ref.name);
        };

        _ = try self.expect(.left_brace, "expected '{' after the patch type");
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var source_sets: std.ArrayList(definition.SourcePatchSet) = .empty;
        while (self.token.tag != .right_brace) {
            const resetting = isWord(self.token, "reset");
            if (resetting) try self.advance();
            const key = try self.parsePatchKey();
            if (seen.contains(key.text)) return self.fail(error.DuplicateField, key.offset, "field is set more than once", key.written);
            try seen.put(self.scratch(), key.text, {});
            if (resetting) {
                const value = try self.resetPatchField(node_index, component_index, key);
                try source_sets.append(self.scratch(), .{ .path = key.text, .value = value, .reset = true });
            } else {
                _ = try self.expect(.colon, "expected ':' after the field path");
                const value = try self.parseValue(1);
                try source_sets.append(self.scratch(), .{ .path = key.text, .value = value });
                try self.patchField(node_index, component_index, key, value);
            }
            if (self.token.tag == .comma) {
                try self.advance();
            } else if (self.token.tag != .right_brace) {
                return self.unexpected("expected ',' or '}' after the field value");
            }
        }
        try self.advance();
        try self.scene.source_patches.append(self.scratch(), .{
            .target = try self.scratch().dupe(u8, self.source[path_start.offset..path_end]),
            .component = type_ref,
            .sets = try source_sets.toOwnedSlice(self.scratch()),
        });
    }

    /// Reads `unrelation source kind -> @entity(target);` and removes exactly one existing edge.
    fn parseRelationRemoval(self: *Parser) ParseError!void {
        try self.advance();
        const source_start = self.token;
        var source_path: std.ArrayList(u8) = .empty;
        var source_end = try self.appendNodePath(&source_path);
        while (self.token.tag == .slash) {
            try self.advance();
            source_end = try self.appendNodePathSegment(&source_path, true);
        }
        const source_index = self.scene.index.get(source_path.items) orelse {
            return self.fail(error.UnknownNodeReference, source_start.offset, "relation removal source names no node of this scene", self.source[source_start.offset..source_end]);
        };

        const first = self.token;
        if (first.tag != .identifier) return self.unexpected("expected a relation type after the source node");
        try self.advance();
        const kind = try self.parseTypeRef(first);
        if (self.session.catalog.relation(kind) == null) {
            return self.fail(error.UnknownRelationType, first.offset, "relation type is not registered in the catalog", kind.name);
        }
        _ = try self.expect(.arrow, "expected '->' after the relation kind");
        _ = try self.expect(.at, "expected '@entity(target)' after the relation kind");
        if (!isWord(self.token, "entity")) return self.unexpected("expected 'entity' after '@'");
        try self.advance();
        _ = try self.expect(.left_paren, "expected '(' after '@entity'");
        const target_start = self.token;
        var target_path: std.ArrayList(u8) = .empty;
        var target_end = try self.appendNodePath(&target_path);
        while (self.token.tag == .slash) {
            try self.advance();
            target_end = try self.appendNodePathSegment(&target_path, true);
        }
        _ = try self.expect(.right_paren, "expected ')' after the relation target");
        _ = try self.expect(.semicolon, "expected ';' after the relation removal");

        const target_index = self.scene.index.get(target_path.items) orelse {
            return self.fail(error.UnknownNodeReference, target_start.offset, "relation removal target names no node of this scene", self.source[target_start.offset..target_end]);
        };
        for (self.pending.items, 0..) |pending, index| {
            if (pending.source != source_index or !pending.kind.eql(kind) or !std.mem.eql(u8, pending.target, target_path.items)) continue;
            _ = self.pending.orderedRemove(index);
            try self.recordRelationRemoval(source_start.offset, source_end, kind, target_start.offset, target_end);
            return;
        }
        for (self.scene.relations.items, 0..) |relation, index| {
            if (relation.source != source_index or relation.target != target_index or !relation.kind.eql(kind)) continue;
            _ = self.scene.relations.orderedRemove(index);
            try self.recordRelationRemoval(source_start.offset, source_end, kind, target_start.offset, target_end);
            return;
        }
        return self.fail(error.RelationNotFound, first.offset, "no relation with this kind and ordered endpoints exists", kind.name);
    }

    fn recordRelationRemoval(
        self: *Parser,
        source_start: usize,
        source_end: usize,
        kind: TypeRef,
        target_start: usize,
        target_end: usize,
    ) ParseError!void {
        try self.scene.source_relation_removals.append(self.scratch(), .{
            .source = try self.scratch().dupe(u8, self.source[source_start..source_end]),
            .relation = .{
                .namespace = try self.scratch().dupe(u8, kind.namespace),
                .name = try self.scratch().dupe(u8, kind.name),
                .version = kind.version,
            },
            .target = try self.scratch().dupe(u8, self.source[target_start..target_end]),
        });
    }

    fn appendNodePath(self: *Parser, path: *std.ArrayList(u8)) ParseError!usize {
        return self.appendNodePathSegment(path, false);
    }

    fn appendNodePathSegment(self: *Parser, path: *std.ArrayList(u8), joined: bool) ParseError!usize {
        const token = self.token;
        const text: []const u8 = switch (token.tag) {
            .identifier => token.text,
            .string => try self.decode(token),
            else => return self.unexpected("expected a node id in the relation endpoint"),
        };
        if (joined) try path.append(self.scratch(), '.');
        try path.appendSlice(self.scratch(), text);
        try self.advance();
        return token.offset + token.text.len;
    }

    /// Reads a patch field path: a NAME, then any number of `.NAME` and `[INTEGER]` steps. The result is the
    /// canonical text that `reflection/path.zig` parses to the same segments. Brackets are the only array syntax,
    /// so `items.2` is rejected, and the path limits of `reflection/path.zig` are checked here, at the path.
    fn parsePatchKey(self: *Parser) ParseError!PatchKey {
        const first = self.token;
        if (first.tag != .identifier) return self.unexpected("expected a field name");
        const scratch_allocator = self.scratch();
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(scratch_allocator, first.text);
        // Source offset just past the last token of the path, so the written form can be borrowed from the source.
        var end: usize = first.offset + first.text.len;
        try self.advance();
        while (true) {
            switch (self.token.tag) {
                .dot => {
                    try self.advance();
                    if (self.token.tag == .integer) {
                        return self.fail(error.InvalidPatchPath, self.token.offset, "array elements are addressed with brackets, as in items[2]", self.token.text);
                    }
                    if (self.token.tag != .identifier) return self.unexpected("expected a field name after '.'");
                    try text.append(scratch_allocator, '.');
                    try text.appendSlice(scratch_allocator, self.token.text);
                    end = self.token.offset + self.token.text.len;
                    try self.advance();
                },
                .left_bracket => {
                    try self.advance();
                    const index = self.token;
                    if (index.tag != .integer) return self.unexpected("expected an array index");
                    if (index.text[0] == '-') return self.fail(error.InvalidPatchPath, index.offset, "array index must not be negative", index.text);
                    _ = std.fmt.parseInt(usize, index.text, 10) catch {
                        return self.fail(error.InvalidPatchPath, index.offset, "array index is out of range", index.text);
                    };
                    try self.advance();
                    const close = try self.expect(.right_bracket, "expected ']' after the array index");
                    end = close.offset + close.text.len;
                    try text.append(scratch_allocator, '[');
                    try text.appendSlice(scratch_allocator, index.text);
                    try text.append(scratch_allocator, ']');
                },
                else => break,
            }
        }
        const written = self.source[first.offset..end];
        _ = path_mod.parse(text.items) catch |err| switch (err) {
            error.PathTooLong, error.PathTooDeep => return self.fail(error.LimitExceeded, first.offset, "field path is longer or deeper than the reflection path limits (512 bytes, 32 segments)", written),
            else => return self.fail(error.InvalidPatchPath, first.offset, "field path is not well formed", written),
        };
        return .{ .text = text.items, .written = written, .offset = first.offset };
    }

    /// Appends one segment of a patch path and returns the source offset just past it. Segments after the
    /// first are joined with '.', which is the id of merged nodes.
    fn appendPathSegment(self: *Parser, path: *std.ArrayList(u8), joined: bool) ParseError!usize {
        const token = self.token;
        const text: []const u8 = switch (token.tag) {
            .identifier => token.text,
            .string => try self.decode(token),
            else => return self.unexpected("expected a node id in the patch target"),
        };
        if (joined) try path.append(self.scratch(), '.');
        try path.appendSlice(self.scratch(), text);
        try self.advance();
        return token.offset + token.text.len;
    }

    /// Sets the field that `key` names inside a draft component, then normalizes the component again. The
    /// path resolves through `reflection/path.zig` (`ReflectValue.setPath`), which replaces only the addressed
    /// value and leaves its siblings. The edit runs on a copy, so a failure leaves the draft unchanged. Normalizing
    /// fills every schema field, so a value of the wrong type or range fails with `InvalidComponentValue`.
    fn patchField(self: *Parser, node_index: u32, component_index: usize, key: PatchKey, value: ReflectValue) ParseError!void {
        const component = &self.scene.nodes.items[node_index].components.items[component_index];
        const bound = self.session.catalog.component(component.type_ref) orelse {
            return self.fail(error.UnknownComponentType, key.offset, "component type is not registered in the catalog", component.type_ref.name);
        };
        var candidate = component.value.clone(self.scratch()) catch |err| return self.scratchFailure(err, key.offset, key.written);
        candidate.setPath(self.scratch(), key.text, &value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PropertyNotFound, error.InvalidArrayIndex => {
                return self.fail(error.PropertyNotFound, key.offset, "field path names no field or element of this component", key.written);
            },
            else => return self.fail(error.InvalidPatchPath, key.offset, "field path could not be applied to this component", key.written),
        };
        component.value = bound.normalize(self.scratch(), &candidate) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail(error.InvalidComponentValue, key.offset, "patched value does not match its schema (wrong type or out of range)", key.written),
        };
    }

    /// Restores one field from the component schema defaults and returns the normalized value retained in provenance.
    fn resetPatchField(self: *Parser, node_index: u32, component_index: usize, key: PatchKey) ParseError!ReflectValue {
        const component = &self.scene.nodes.items[node_index].components.items[component_index];
        const bound = self.session.catalog.component(component.type_ref) orelse {
            return self.fail(error.UnknownComponentType, key.offset, "component type is not registered in the catalog", component.type_ref.name);
        };
        if (!isResetPath(key.text)) return self.fail(error.InvalidPatchPath, key.offset, "reset paths address object fields only", key.written);
        var candidate = component.value.clone(self.scratch()) catch |err| return self.scratchFailure(err, key.offset, key.written);
        removePatchPath(self.scratch(), &candidate, key.text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PropertyNotFound => return self.fail(error.PropertyNotFound, key.offset, "field path names no field of this component", key.written),
            else => return self.fail(error.InvalidPatchPath, key.offset, "field path could not be reset", key.written),
        };
        component.value = bound.normalize(self.scratch(), &candidate) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail(error.InvalidComponentValue, key.offset, "reset value does not match its schema", key.written),
        };
        if (component.value.getPath(key.text)) |value| return value.*;
        return .null;
    }

    fn isResetPath(path: []const u8) bool {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, '[') != null or std.mem.indexOfScalar(u8, path, ']') != null) return false;
        for (path) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '.')) return false;
        return true;
    }

    fn removePatchPath(allocator: std.mem.Allocator, root: *ReflectValue, path: []const u8) anyerror!void {
        if (path.len == 0) return error.InvalidPatchPath;
        var current = root;
        while (std.meta.activeTag(current.*) == .optional) current = current.optional orelse return error.PropertyNotFound;
        if (std.mem.indexOfScalar(u8, path, '.')) |dot| {
            switch (current.*) {
                .object => |fields| {
                    for (fields) |*field| if (std.mem.eql(u8, field.name, path[0..dot])) {
                        return removePatchPath(allocator, &field.value, path[dot + 1 ..]);
                    };
                    return error.PropertyNotFound;
                },
                .tagged => |*tagged| {
                    if (!std.mem.eql(u8, tagged.tag, path[0..dot])) return error.PropertyNotFound;
                    const payload = tagged.value orelse return error.PropertyNotFound;
                    return removePatchPath(allocator, payload, path[dot + 1 ..]);
                },
                else => return error.InvalidPatchPath,
            }
        }
        switch (current.*) {
            .object => |fields| {
                var found: ?usize = null;
                for (fields, 0..) |field, index| if (std.mem.eql(u8, field.name, path)) {
                    found = index;
                    break;
                };
                const index = found orelse return error.PropertyNotFound;
                const result = try allocator.alloc(ReflectValue.ObjectField, fields.len - 1);
                @memcpy(result[0..index], fields[0..index]);
                @memcpy(result[index..], fields[index + 1 ..]);
                current.* = .{ .object = result };
            },
            else => return error.InvalidPatchPath,
        }
    }

    /// Maps an allocation failure of a scratch copy to `OutOfMemory`, and any other failure to `InvalidComponentValue`.
    fn scratchFailure(self: *const Parser, err: anyerror, offset: usize, subject: []const u8) ParseError {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return self.fail(error.InvalidComponentValue, offset, "component value could not be copied for a patch", subject);
    }

    fn decode(self: *Parser, token: Token) ParseError![]u8 {
        return lex.decodeString(self.scratch(), token.text) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidEscape => self.fail(error.InvalidEscape, token.offset, "invalid escape sequence in string", token.text),
        };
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

    fn box(self: *Parser, value: ReflectValue) ParseError!*ReflectValue {
        const slot = try self.scratch().create(ReflectValue);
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

    /// Reports a failure located in this document.
    fn fail(self: *const Parser, err: ParseError, offset: usize, message: []const u8, subject: []const u8) ParseError {
        return self.session.report(err, self.source_name, self.source, offset, message, subject);
    }

    /// Reports a failure located in the including document, which holds the arguments of this document.
    /// Without a call, the failure is located in this document.
    fn failAtCall(self: *const Parser, err: ParseError, offset: usize, message: []const u8, subject: []const u8) ParseError {
        if (self.call) |call| {
            return self.session.report(err, call.source_name, call.source, offset, message, subject);
        }
        return self.fail(err, offset, message, subject);
    }
};

fn isWord(token: Token, word: []const u8) bool {
    return token.tag == .identifier and std.mem.eql(u8, token.text, word);
}

fn findComponent(components: []const DraftComponent, type_ref: TypeRef) ?usize {
    for (components, 0..) |component, i| {
        if (component.type_ref.eql(type_ref)) return i;
    }
    return null;
}

/// Returns the scalar type named `name`, or null when the name is not one of the grammar's scalar names.
fn parameterType(name: []const u8) ?ParamType {
    for (parameter_types) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.kind;
    }
    return null;
}

/// Converts a value to the type of a parameter, or returns null when it does not fit. Integers
/// convert to floats, and an integer must lie inside the range of its type.
fn coerce(value: ReflectValue, kind: ParamType) ?ReflectValue {
    switch (kind.kind) {
        .boolean => return switch (value) {
            .boolean => value,
            else => null,
        },
        .text => return switch (value) {
            .string => value,
            else => null,
        },
        .unsigned, .signed => {
            const number: i128 = switch (value) {
                .unsigned => |v| @as(i128, v),
                .signed => |v| @as(i128, v),
                else => return null,
            };
            const bits: u7 = @intCast(kind.bits);
            const low: i128 = if (kind.kind == .unsigned) 0 else -(@as(i128, 1) << (bits - 1));
            const high: i128 = if (kind.kind == .unsigned) (@as(i128, 1) << bits) - 1 else (@as(i128, 1) << (bits - 1)) - 1;
            if (number < low or number > high) return null;
            return if (kind.kind == .unsigned)
                .{ .unsigned = @intCast(number) }
            else
                .{ .signed = @intCast(number) };
        },
        .float => {
            const number: f64 = switch (value) {
                .float => |v| v,
                .unsigned => |v| @floatFromInt(v),
                .signed => |v| @floatFromInt(v),
                else => return null,
            };
            if (!std.math.isFinite(number)) return null;
            if (kind.bits == 32 and @abs(number) > std.math.floatMax(f32)) return null;
            return .{ .float = number };
        },
    }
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

const Position = struct {
    line: u32,
    column: u32,
};
