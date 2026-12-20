//! Canonical writer for ZSN, the textual scene notation (A06.4). It writes version 1 by default and
//! accepts explicit version 2 include, field-set/reset, component-removal and relation-removal operations.
//!
//! The output is canonical, so one definition and one ordered patch list always give the same bytes:
//! - Entities are written depth first. Roots and the children of each entity follow the byte order of
//!   their ids. Inside an entity come its components (by kind), its outgoing relations (by kind, then
//!   target) and its child entities.
//! - Every component writes every field of its value, in name order. Values are normalized through the
//!   catalog first, as `zsn.parse` does, so a default that the definition leaves out is written out.
//! - Kinds always carry their version, as in `game.Health@1`.
//! - Integers are plain decimal. A float uses the shortest decimal form that reads back as the same
//!   `f64`, and always contains `.` or an exponent, so the lexer reads it as a float.
//! - Strings use the escapes that `zsn_lexer.decodeString` reads. A string that is a NAME other than
//!   `null`, `true` or `false` is written bare, which is the form of an enum name. The parser reads both
//!   forms as the same string.
//! - Each asset dependency is written as `@asset("uri")` at every component string equal to its URI.
//!   A relation is written inside its source entity, and its target may be declared later.
//!
//! A `Definition` does not retain include or patch provenance. Version 2 operations therefore come from explicit
//! writer options: the base definition is written first, then includes, then field-set/reset, component-removal and
//! relation-removal patches in order. Added-child patches are materialized as nested `entity` declarations; later
//! field/component-removal patches to those children are folded into the emitted entity.
//!
//! Not every definition has a ZSN version 1 form. The writer rejects template use, template references
//! and asset dependencies that no component value names, because the grammar has no way to write them.
//! It also rejects names and values that the parser would read differently.
//!
//! Ownership: the writer keeps neither the definition nor the catalog. `writeAlloc` returns memory that
//! the caller frees with the same allocator. Temporary memory lives in one arena that is freed before
//! the call returns, on success and on failure.

const std = @import("std");
const engine = @import("engine");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const validate = @import("validate.zig");
const zsn = @import("zsn.zig");
const patch_mod = @import("patch.zig");

const ReflectValue = engine.ReflectValue;
const ObjectField = ReflectValue.ObjectField;
const Definition = definition.Definition;
const Component = definition.Component;
const Node = definition.Node;
const Relation = definition.Relation;
const TypeRef = definition.TypeRef;

/// Every failure of `writeAlloc` and `writeBuffer`. Failures of the definition itself, such as
/// `UnknownComponentType` or `RequiredRelationCycle`, pass through unchanged.
pub const WriteError = definition.Error || error{
    /// `writeBuffer` got a buffer shorter than the document. The buffer is left unchanged.
    NoSpaceLeft,
    /// The document is longer than `Options.limits.max_source_bytes`, or the scene has more entities
    /// than `Options.limits.max_nodes`. `zsn.parse` with the same limits would reject it.
    LimitExceeded,
    /// Entities or values nest deeper than `Options.limits.max_nesting`. `zsn.parse` would reject them.
    NestingTooDeep,
    /// The definition uses a construct that ZSN version 1 cannot express: template use, template
    /// references, or an asset dependency that no component value names.
    UnsupportedFeature,
    /// A requested patch operation is not expressible by the ZSN v2 grammar.
    UnsupportedPatch,
    /// A scene, node, kind, field or variant name, a string, a number or an asset dependency cannot be
    /// written so that `zsn.parse` reads back the same definition.
    InvalidValue,
    /// An include URI, alias, parent, or argument cannot be represented by the ZSN grammar.
    InvalidInclude,
    /// The definition was not parsed from ZSN and has no source-level document to preserve.
    MissingSourceDocument,
};

/// Returns the authored ZSN document retained by `zsn.parse`, including version 2 include and patch syntax.
/// This preserves source provenance exactly; use `writeAlloc` for canonical serialization of a flattened Definition.
/// The caller owns the returned bytes and frees them with `allocator`. Errors: `MissingSourceDocument`, `OutOfMemory`.
pub fn writeParsed(allocator: std.mem.Allocator, def: *const Definition) WriteError![]u8 {
    const source = def.source_document orelse return error.MissingSourceDocument;
    return allocator.dupe(u8, source.text);
}

/// One authored ZSN document in a source bundle. `uri` is its stable asset identity; `text` is kept
/// verbatim so comments and formatting survive. Each document remains a separate output entry.
pub const SourceBundleDocument = struct {
    uri: []const u8,
    text: []const u8,
};

/// A separately preserved set of source documents. `root_uri` identifies the entry document;
/// references and aliases in each document's authored `include` statements preserve the graph edges.
pub const SourceBundle = struct {
    root_uri: []const u8,
    documents: []const SourceBundleDocument,
};

/// Allocates an owned copy of a source bundle, retaining each document independently and in input order.
/// This is the lossless output path for tooling that has the authored bytes for the root and resolved includes;
/// unlike `writeExpanded`, it does not merge or canonicalize document text. The caller frees the returned
/// bundle with `deinit`. Errors: `InvalidSourceBundle`, `OutOfMemory`.
pub fn writeSourceBundle(allocator: std.mem.Allocator, source: SourceBundle) error{ InvalidSourceBundle, OutOfMemory }!OwnedSourceBundle {
    if (source.root_uri.len == 0 or source.documents.len == 0) return error.InvalidSourceBundle;
    var has_root = false;
    for (source.documents) |document| {
        if (std.mem.eql(u8, source.root_uri, document.uri)) has_root = true;
    }
    if (!has_root) return error.InvalidSourceBundle;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const owned = arena.allocator();
    const root_uri = try owned.dupe(u8, source.root_uri);
    const documents = try owned.alloc(SourceBundleDocument, source.documents.len);
    for (source.documents, 0..) |document, index| {
        if (document.uri.len == 0 or document.text.len == 0) return error.InvalidSourceBundle;
        for (source.documents[0..index]) |prior| {
            if (std.mem.eql(u8, prior.uri, document.uri)) return error.InvalidSourceBundle;
        }
        documents[index] = .{ .uri = try owned.dupe(u8, document.uri), .text = try owned.dupe(u8, document.text) };
    }
    return .{ .arena = arena, .root_uri = root_uri, .documents = documents };
}

/// Creates a lossless bundle from a parsed definition and the source documents its resolver fetched.
/// The caller supplies the stable URI of the root document; included-document URIs come from the resolver's
/// identity callback when available, otherwise from the authored include path. Text for the root and every
/// included document is copied into the owned result.
/// Errors: `MissingSourceDocument`, `InvalidSourceBundle`, `OutOfMemory`.
pub fn writeParsedSourceBundle(
    allocator: std.mem.Allocator,
    root_uri: []const u8,
    def: *const Definition,
) error{ MissingSourceDocument, InvalidSourceBundle, OutOfMemory }!OwnedSourceBundle {
    const source = def.source_document orelse return error.MissingSourceDocument;
    const documents = try allocator.alloc(SourceBundleDocument, source.included_documents.len + 1);
    defer allocator.free(documents);
    documents[0] = .{ .uri = root_uri, .text = source.text };
    for (source.included_documents, documents[1..]) |included, *document| {
        document.* = .{ .uri = included.uri, .text = included.text };
    }
    return writeSourceBundle(allocator, .{ .root_uri = root_uri, .documents = documents });
}

/// Owned result of `writeSourceBundle`.
pub const OwnedSourceBundle = struct {
    arena: std.heap.ArenaAllocator,
    root_uri: []const u8,
    documents: []const SourceBundleDocument,

    /// Frees all copied identities and source bytes.
    pub fn deinit(self: *OwnedSourceBundle) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Resolves a ZSN source document and writes its resulting composition as one canonical, flattened ZSN v1 document.
/// Included documents, parameters and patches are applied during parsing; the result can therefore be loaded without
/// an include resolver. This deliberately drops authored source structure in the output. Use `writeParsed` when that
/// source provenance must be preserved. The included document bytes only need to remain alive during this call.
/// Errors: every `zsn.ParseError` and `WriteError`.
pub fn writeExpanded(
    allocator: std.mem.Allocator,
    catalog: *const binding.Catalog,
    source: []const u8,
    parse_options: zsn.Options,
    diagnostic: ?*zsn.ParseDiagnostic,
) (zsn.ParseError || WriteError)![]u8 {
    var resolved = try zsn.parse(allocator, source, catalog, parse_options, diagnostic);
    defer resolved.deinit();
    return writeAlloc(allocator, catalog, &resolved, .{ .limits = parse_options.limits });
}

/// Options of the writer.
pub const Options = struct {
    /// Bounds that the written document must satisfy. With the same limits, `zsn.parse` accepts the output.
    limits: zsn.Limits = .{},
    /// Output grammar version. Version 1 rejects non-empty `includes` or `patches`.
    version: Version = .v1,
    /// Includes to emit. Each one is placed at scene scope or inside `parent`.
    includes: []const IncludeUse = &.{},
    /// Ordered field-set/reset, component-removal, add-child and relation-removal patches to emit after includes.
    /// Added children are written as entity declarations; later field/removal patches targeting them are folded into
    /// the entity. Other patch kinds are unsupported.
    patches: []const patch_mod.Patch = &.{},
};

/// Grammar version emitted by the writer.
pub const Version = enum { v1, v2 };

/// One source include statement. The included scene's roots become children of `parent`, or remain roots when null.
pub const IncludeUse = struct {
    /// Full scene reference such as `project://scenes/enemy.zsn#Enemy`.
    uri: []const u8,
    /// Include alias used to scope imported node ids.
    alias: []const u8,
    /// Optional node that hosts the included roots.
    parent: ?[]const u8 = null,
    /// Arguments passed to the included scene's declared parameters.
    arguments: []const IncludeArgument = &.{},
};

/// One named value passed to an include's declared parameters.
pub const IncludeArgument = struct {
    name: []const u8,
    value: ReflectValue,
};

/// Writes `def` as ZSN text in memory that the caller owns. `catalog` normalizes component values and
/// checks their kinds, exactly as `zsn.parse` does. `def` is not modified. The caller frees the result
/// with `allocator`. Errors: every error in `WriteError`. On error the caller owns nothing.
pub fn writeAlloc(
    allocator: std.mem.Allocator,
    catalog: *const binding.Catalog,
    def: *const Definition,
    options: Options,
) WriteError![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var plan = try Plan.init(arena.allocator(), catalog, def, options);
    const length = try plan.measure();
    const bytes = try allocator.alloc(u8, length);
    errdefer allocator.free(bytes);
    var out: Out = .{ .buffer = bytes };
    try plan.emit(&out);
    return bytes;
}

/// Writes `def` into `buffer` and returns the written prefix. The length is computed before anything is
/// written, so a buffer that is too short fails with `error.NoSpaceLeft` and stays unchanged. `allocator`
/// provides temporary memory only. Errors: every error in `WriteError`.
pub fn writeBuffer(
    allocator: std.mem.Allocator,
    catalog: *const binding.Catalog,
    def: *const Definition,
    buffer: []u8,
    options: Options,
) WriteError![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var plan = try Plan.init(arena.allocator(), catalog, def, options);
    const length = try plan.measure();
    if (length > buffer.len) return error.NoSpaceLeft;
    var out: Out = .{ .buffer = buffer[0..length] };
    try plan.emit(&out);
    return buffer[0..length];
}

/// Reserved first words of a component kind at the start of an entity member.
const component_reserved = [_][]const u8{ "entity", "relation", "include", "patch" };
/// Reserved first words of a relation kind: `required` comes between `relation` and the kind.
const relation_reserved = [_][]const u8{"required"};

fn cloneIncludes(allocator: std.mem.Allocator, def: *const Definition, source: []const IncludeUse) WriteError![]const IncludeUse {
    const result = try allocator.alloc(IncludeUse, source.len);
    for (source, result, 0..) |include, *dst, index| {
        const hash = std.mem.lastIndexOfScalar(u8, include.uri, '#') orelse return error.InvalidInclude;
        if (hash == 0 or hash + 1 == include.uri.len or !isName(include.uri[hash + 1 ..]) or !isName(include.alias)) return error.InvalidInclude;
        for (source[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.alias, include.alias)) return error.InvalidInclude;
        }
        if (include.parent) |parent| {
            if (!definitionHasNode(def, parent)) return error.InvalidInclude;
        }
        const args = try allocator.alloc(IncludeArgument, include.arguments.len);
        for (include.arguments, args, 0..) |arg, *owned, arg_index| {
            if (!isName(arg.name)) return error.InvalidInclude;
            for (include.arguments[0..arg_index]) |earlier| {
                if (std.mem.eql(u8, earlier.name, arg.name)) return error.InvalidInclude;
            }
            var value = arg.value.clone(allocator) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
            try prepareValue(&value);
            owned.* = .{ .name = try allocator.dupe(u8, arg.name), .value = value };
        }
        dst.* = .{
            .uri = try allocator.dupe(u8, include.uri),
            .alias = try allocator.dupe(u8, include.alias),
            .parent = if (include.parent) |parent| try allocator.dupe(u8, parent) else null,
            .arguments = args,
        };
    }
    return result;
}

fn clonePatches(allocator: std.mem.Allocator, def: *const Definition, source: []const patch_mod.Patch) WriteError![]const patch_mod.Patch {
    const result = try allocator.alloc(patch_mod.Patch, source.len);
    var added_nodes: std.StringHashMapUnmanaged(void) = .empty;
    for (source, result) |operation, *dst| switch (operation) {
        .set => |set| {
            if (!isZsnPatchPath(set.path)) return error.InvalidValue;
            var value = set.value.clone(allocator) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
            try prepareValue(&value);
            dst.* = .{ .set = .{
                .node = try allocator.dupe(u8, set.node),
                .component = .{
                    .namespace = try allocator.dupe(u8, set.component.namespace),
                    .name = try allocator.dupe(u8, set.component.name),
                    .version = set.component.version,
                },
                .path = try allocator.dupe(u8, set.path),
                .value = value,
            } };
        },
        .reset => |reset| {
            if (!isZsnResetPath(reset.path)) return error.InvalidValue;
            if ((!definitionHasNode(def, reset.node) and !added_nodes.contains(reset.node)) or std.mem.indexOfScalar(u8, reset.node, '/') != null) return error.InvalidValue;
            if (!isKindWritable(reset.component, &.{ "entity", "relation", "include", "patch", "remove" })) return error.InvalidValue;
            dst.* = .{ .reset = .{
                .node = try allocator.dupe(u8, reset.node),
                .component = .{
                    .namespace = try allocator.dupe(u8, reset.component.namespace),
                    .name = try allocator.dupe(u8, reset.component.name),
                    .version = reset.component.version,
                },
                .path = try allocator.dupe(u8, reset.path),
            } };
        },
        .remove_component => |selector| {
            if ((!definitionHasNode(def, selector.node) and !added_nodes.contains(selector.node)) or std.mem.indexOfScalar(u8, selector.node, '/') != null) return error.InvalidValue;
            if (!isKindWritable(selector.component, &.{ "entity", "relation", "include", "patch", "remove" })) return error.InvalidValue;
            dst.* = .{ .remove_component = .{
                .node = try allocator.dupe(u8, selector.node),
                .component = .{
                    .namespace = try allocator.dupe(u8, selector.component.namespace),
                    .name = try allocator.dupe(u8, selector.component.name),
                    .version = selector.component.version,
                },
            } };
        },
        .remove_relation => |remove| {
            if (!definitionHasNode(def, remove.source) or !definitionHasNode(def, remove.target)) return error.UnknownNodeReference;
            if (!isKindWritable(remove.relation, &relation_reserved)) return error.InvalidValue;
            dst.* = .{ .remove_relation = .{
                .relation = .{
                    .namespace = try allocator.dupe(u8, remove.relation.namespace),
                    .name = try allocator.dupe(u8, remove.relation.name),
                    .version = remove.relation.version,
                },
                .source = try allocator.dupe(u8, remove.source),
                .target = try allocator.dupe(u8, remove.target),
            } };
        },
        .add_child => |add| {
            if (!definition.isValidNodeId(add.id)) return error.InvalidValue;
            if (add.template != null) return error.UnsupportedFeature;
            const components = try allocator.alloc(Component, add.components.len);
            for (add.components, components) |component, *copy| {
                var value = component.value.clone(allocator) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
                try prepareValue(&value);
                copy.* = .{
                    .type_ref = .{
                        .namespace = try allocator.dupe(u8, component.type_ref.namespace),
                        .name = try allocator.dupe(u8, component.type_ref.name),
                        .version = component.type_ref.version,
                    },
                    .value = value,
                };
            }
            dst.* = .{ .add_child = .{
                .parent = if (add.parent) |parent| try allocator.dupe(u8, parent) else null,
                .id = try allocator.dupe(u8, add.id),
                .components = components,
            } };
            try added_nodes.put(allocator, add.id, {});
        },
        else => return error.UnsupportedPatch,
    };
    return result;
}

fn definitionHasNode(def: *const Definition, id: []const u8) bool {
    for (def.nodes) |node| if (std.mem.eql(u8, node.id, id)) return true;
    return false;
}

/// ZSN v2 patch keys support identifier fields and numeric bracket indices, without reflection-path escapes.
fn isZsnPatchPath(path: []const u8) bool {
    var i: usize = 0;
    while (true) {
        const start = i;
        while (i < path.len and (isNameStart(path[i]) or (path[i] >= '0' and path[i] <= '9'))) : (i += 1) {}
        if (i == start or !isNameStart(path[start])) return false;
        while (i < path.len) {
            if (path[i] == '.') {
                i += 1;
                break;
            }
            if (path[i] == '[') {
                i += 1;
                const digits = i;
                while (i < path.len and std.ascii.isDigit(path[i])) : (i += 1) {}
                if (digits == i or i >= path.len or path[i] != ']') return false;
                i += 1;
                continue;
            }
            return false;
        }
        if (i == path.len) return true;
    }
}

/// ZSN reset patches remove object fields, matching `composition.Patch.reset`; array elements are not fields.
fn isZsnResetPath(path: []const u8) bool {
    if (!isZsnPatchPath(path) or std.mem.indexOfScalar(u8, path, '[') != null) return false;
    return true;
}

/// Everything the writer needs, computed once. Values are normalized and checked in `init`, so the
/// two emit passes (measure, then write) only fail on length.
const Plan = struct {
    def: *const Definition,
    /// Base nodes plus children introduced by `add_child` patches, with supported later edits folded in.
    nodes: []const Node,
    limits: zsn.Limits,
    version: Version,
    includes: []const IncludeUse,
    patches: []const patch_mod.Patch,
    extra_dependencies: []const definition.AssetReference,
    /// Node indexes ordered by (parent id, node id). Roots have no parent, so they sort first.
    entity_order: []usize,
    /// Relation indexes ordered by (source id, kind, target id).
    relation_order: []usize,
    /// Normalized components of each node, indexed like `def.nodes`, each list ordered by kind.
    components: []const []const Component,
    /// Set for each asset dependency once a component string names it in the current pass.
    dependency_used: []bool,
    extra_dependency_used: []bool,

    fn init(
        arena: std.mem.Allocator,
        catalog: *const binding.Catalog,
        def: *const Definition,
        options: Options,
    ) WriteError!Plan {
        try validate.checkDefinition(arena, def.structure(), catalog, null);
        if (!isName(def.name)) return error.InvalidValue;
        if (def.nodes.len > options.limits.max_nodes) return error.LimitExceeded;
        if (options.version == .v1 and (options.includes.len != 0 or options.patches.len != 0)) return error.UnsupportedFeature;
        if (options.includes.len > options.limits.max_includes) return error.LimitExceeded;
        const includes = try cloneIncludes(arena, def, options.includes);
        const patches = try clonePatches(arena, def, options.patches);
        var extra_dependencies: []const definition.AssetReference = &.{};
        var output_nodes: []const Node = def.nodes;
        if (patches.len != 0) {
            var effective = try patch_mod.variant(arena, def, .{ .catalog = catalog, .patches = patches });
            defer effective.deinit();
            if (effective.nodes.len > options.limits.max_nodes) return error.LimitExceeded;
            var additions: std.ArrayList(Node) = .empty;
            for (effective.nodes) |node| {
                if (definitionHasNode(def, node.id)) continue;
                var was_added = false;
                for (patches) |operation| switch (operation) {
                    .add_child => |add| if (std.mem.eql(u8, add.id, node.id)) {
                        was_added = true;
                        break;
                    },
                    else => {},
                };
                if (!was_added) return error.UnsupportedPatch;
                if (node.template != null) return error.UnsupportedFeature;
                const added_components = try arena.alloc(Component, node.components.len);
                for (node.components, added_components) |component, *copy| {
                    copy.* = .{
                        .type_ref = .{
                            .namespace = try arena.dupe(u8, component.type_ref.namespace),
                            .name = try arena.dupe(u8, component.type_ref.name),
                            .version = component.type_ref.version,
                        },
                        .value = component.value.clone(arena) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue,
                    };
                }
                try additions.append(arena, .{
                    .id = try arena.dupe(u8, node.id),
                    .parent = if (node.parent) |parent| try arena.dupe(u8, parent) else null,
                    .components = added_components,
                });
            }
            if (additions.items.len != 0) {
                const owned_nodes = try arena.alloc(Node, def.nodes.len + additions.items.len);
                @memcpy(owned_nodes[0..def.nodes.len], def.nodes);
                @memcpy(owned_nodes[def.nodes.len..], additions.items);
                output_nodes = owned_nodes;
            }
            const copied = try arena.alloc(definition.AssetReference, effective.asset_dependencies.len);
            for (effective.asset_dependencies, copied) |dependency, *dst| {
                dst.* = .{ .uri = try arena.dupe(u8, dependency.uri) };
            }
            extra_dependencies = copied;
        }
        if (def.template_refs.len != 0) return error.UnsupportedFeature;
        for (def.nodes) |node| {
            if (node.template != null) return error.UnsupportedFeature;
        }
        for (def.asset_dependencies, 0..) |dependency, i| {
            for (def.asset_dependencies[0..i]) |earlier| {
                // The parser records one dependency per URI, so a repeated URI cannot round-trip.
                if (std.mem.eql(u8, earlier.uri, dependency.uri)) return error.InvalidValue;
            }
        }

        const components = try arena.alloc([]const Component, output_nodes.len);
        for (output_nodes, components) |node, *slot| {
            const list = try arena.alloc(Component, node.components.len);
            for (node.components, list) |component, *written| {
                if (!isKindWritable(component.type_ref, &component_reserved)) return error.InvalidValue;
                const bound = catalog.component(component.type_ref) orelse return error.UnknownComponentType;
                const normalized = bound.normalize(arena, &component.value) catch |err| return normalizeError(err);
                written.* = .{ .type_ref = component.type_ref, .value = normalized };
                try prepareValue(&written.value);
            }
            std.mem.sort(Component, list, {}, componentLessThan);
            slot.* = list;
        }

        for (def.relations) |relation| {
            if (!isKindWritable(relation.relation, &relation_reserved)) return error.InvalidValue;
        }

        const entity_order = try arena.alloc(usize, output_nodes.len);
        for (entity_order, 0..) |*slot, i| slot.* = i;
        std.mem.sort(usize, entity_order, output_nodes, entityLessThan);

        const relation_order = try arena.alloc(usize, def.relations.len);
        for (relation_order, 0..) |*slot, i| slot.* = i;
        std.mem.sort(usize, relation_order, def.relations, relationLessThan);

        const used = try arena.alloc(bool, def.asset_dependencies.len);
        @memset(used, false);
        const extra_used = try arena.alloc(bool, extra_dependencies.len);
        @memset(extra_used, false);

        return .{
            .def = def,
            .nodes = output_nodes,
            .limits = options.limits,
            .version = options.version,
            .includes = includes,
            .patches = patches,
            .extra_dependencies = extra_dependencies,
            .entity_order = entity_order,
            .relation_order = relation_order,
            .components = components,
            .dependency_used = used,
            .extra_dependency_used = extra_used,
        };
    }

    /// Returns the document length, or an error when the document would not parse with the plan's limits.
    fn measure(self: *Plan) WriteError!usize {
        var counter: Out = .{ .buffer = null };
        try self.emit(&counter);
        if (counter.len > self.limits.max_source_bytes) return error.LimitExceeded;
        return counter.len;
    }

    fn emit(self: *Plan, out: *Out) WriteError!void {
        @memset(self.dependency_used, false);
        @memset(self.extra_dependency_used, false);
        try out.bytes("zsn ");
        try out.decimal(u32, if (self.version == .v1) zsn.version_1 else zsn.version_2);
        try out.bytes(";\nscene ");
        try out.bytes(self.def.name);
        const roots = self.childRange(null);
        if (roots.start == roots.end and self.includeCount(null) == 0 and self.patches.len == 0) {
            try out.bytes(" {}\n");
        } else {
            try out.bytes(" {\n");
            for (self.entity_order[roots.start..roots.end]) |index| try self.writeEntity(out, index, 1);
            try self.writeIncludes(out, null, 1);
            try self.writePatches(out, 1);
            try out.bytes("}\n");
        }
        for (self.dependency_used) |used| {
            if (!used) return error.UnsupportedFeature;
        }
        for (self.extra_dependency_used) |used| {
            if (!used) return error.UnsupportedFeature;
        }
    }

    /// Writes one entity at `depth` (top-level entities have depth 1). The depth checks mirror the
    /// parser: an entity needs `depth <= max_nesting`, its components need `depth + 1`, and a field
    /// value needs `depth + 2`.
    fn writeEntity(self: *Plan, out: *Out, index: usize, depth: u32) WriteError!void {
        if (depth > self.limits.max_nesting) return error.NestingTooDeep;
        const node = self.nodes[index];
        const components = self.components[index];
        const relations = self.relationRange(node.id);
        const children = self.childRange(node.id);
        const includes = self.includeCount(node.id);
        const members = components.len + (relations.end - relations.start) + (children.end - children.start) + includes;

        try out.indent(depth);
        try out.bytes("entity ");
        try writeNodeId(out, node.id);
        if (members == 0) {
            try out.bytes(" {}\n");
            return;
        }
        try out.bytes(" {\n");
        if (components.len > 0 and depth + 1 > self.limits.max_nesting) return error.NestingTooDeep;
        for (components) |component| {
            const fields = switch (component.value) {
                .object => |list| list,
                else => return error.InvalidValue,
            };
            try out.indent(depth + 1);
            try writeKind(out, component.type_ref);
            try out.bytes(" ");
            try self.writeFields(out, fields, depth + 2);
            try out.bytes("\n");
        }
        for (self.relation_order[relations.start..relations.end]) |edge| {
            const relation = self.def.relations[edge];
            try out.indent(depth + 1);
            try out.bytes("relation ");
            if (relation.required) try out.bytes("required ");
            try writeKind(out, relation.relation);
            try out.bytes(" -> @entity(");
            try writeNodeId(out, relation.target);
            try out.bytes(");\n");
        }
        try self.writeIncludes(out, node.id, depth + 1);
        for (self.entity_order[children.start..children.end]) |child| {
            try self.writeEntity(out, child, depth + 1);
        }
        try out.indent(depth);
        try out.bytes("}\n");
    }

    fn includeCount(self: *const Plan, parent: ?[]const u8) usize {
        var count: usize = 0;
        for (self.includes) |include| {
            if (optionalTextEql(include.parent, parent)) count += 1;
        }
        return count;
    }

    fn writeIncludes(self: *Plan, out: *Out, parent: ?[]const u8, depth: u32) WriteError!void {
        for (self.includes) |include| {
            if (!optionalTextEql(include.parent, parent)) continue;
            if (depth > self.limits.max_nesting) return error.NestingTooDeep;
            try out.indent(depth);
            try out.bytes("include ");
            try writeQuoted(out, include.uri);
            try out.bytes(" as ");
            try out.bytes(include.alias);
            if (include.arguments.len > 0) {
                try out.byte('(');
                for (include.arguments, 0..) |argument, index| {
                    if (index > 0) try out.bytes(", ");
                    try out.bytes(argument.name);
                    try out.bytes(": ");
                    try self.writeValue(out, &argument.value, depth + 1);
                }
                try out.byte(')');
            }
            try out.bytes(";\n");
        }
    }

    fn writePatches(self: *Plan, out: *Out, depth: u32) WriteError!void {
        for (self.patches) |operation| switch (operation) {
            .set => |set| {
                if (self.isAddedNode(set.node)) continue;
                try out.indent(depth);
                try out.bytes("patch ");
                try writeNodeId(out, set.node);
                try out.byte(' ');
                try writeKind(out, set.component);
                try out.bytes(" { ");
                try out.bytes(set.path);
                try out.bytes(": ");
                try self.writeValue(out, &set.value, depth + 2);
                try out.bytes(" }\n");
            },
            .reset => |reset| {
                if (self.isAddedNode(reset.node)) continue;
                try out.indent(depth);
                try out.bytes("patch ");
                try writeNodeId(out, reset.node);
                try out.byte(' ');
                try writeKind(out, reset.component);
                try out.bytes(" { reset ");
                try out.bytes(reset.path);
                try out.bytes(" }\n");
            },
            .remove_component => |selector| {
                if (self.isAddedNode(selector.node)) continue;
                try out.indent(depth);
                try out.bytes("patch ");
                try writeNodeId(out, selector.node);
                try out.bytes(" remove ");
                try writeKind(out, selector.component);
                try out.bytes(";\n");
            },
            .remove_relation => |remove| {
                if (self.isAddedNode(remove.source) or self.isAddedNode(remove.target)) return error.UnsupportedPatch;
                try out.indent(depth);
                try out.bytes("unrelation ");
                try writePatchNodePath(out, remove.source, self.includes);
                try out.byte(' ');
                try writeKind(out, remove.relation);
                try out.bytes(" -> @entity(");
                try writePatchNodePath(out, remove.target, self.includes);
                try out.bytes(");\n");
            },
            .add_child => {}, // Added children are emitted as nested entity declarations above.
            else => return error.UnsupportedPatch,
        };
    }

    fn isAddedNode(self: *const Plan, id: []const u8) bool {
        if (definitionHasNode(self.def, id)) return false;
        return definitionHasNodeNodes(self.nodes, id);
    }

    /// Writes `{ name: value, ... }`. Each field value is written at `value_depth`.
    fn writeFields(self: *Plan, out: *Out, fields: []const ObjectField, value_depth: u32) WriteError!void {
        try out.bytes("{");
        if (fields.len > 0) {
            try out.bytes(" ");
            for (fields, 0..) |field, i| {
                if (i > 0) try out.bytes(", ");
                try out.bytes(field.name);
                try out.bytes(": ");
                try self.writeValue(out, &field.value, value_depth);
            }
            try out.bytes(" ");
        }
        try out.bytes("}");
    }

    fn writeValue(self: *Plan, out: *Out, value: *const ReflectValue, depth: u32) WriteError!void {
        if (depth > self.limits.max_nesting) return error.NestingTooDeep;
        switch (value.*) {
            .null => try out.bytes("null"),
            .boolean => |flag| try out.bytes(if (flag) "true" else "false"),
            .signed => |number| try out.decimal(i64, number),
            .unsigned => |number| try out.decimal(u64, number),
            .float => |number| try writeFloat(out, number),
            .string => |text| try self.writeString(out, text),
            .array => |items| {
                try out.bytes("[");
                for (items, 0..) |*item, i| {
                    if (i > 0) try out.bytes(", ");
                    try self.writeValue(out, item, depth + 1);
                }
                try out.bytes("]");
            },
            .object => |fields| try self.writeFields(out, fields, depth + 1),
            .optional => |maybe| {
                if (maybe) |inner| {
                    try out.bytes("some(");
                    try self.writeValue(out, inner, depth + 1);
                    try out.bytes(")");
                } else {
                    try out.bytes("null");
                }
            },
            .tagged => |tagged| {
                try out.bytes(tagged.tag);
                try out.bytes("(");
                if (tagged.value) |inner| try self.writeValue(out, inner, depth + 1);
                try out.bytes(")");
            },
        }
    }

    /// A string equal to an asset dependency becomes `@asset("uri")`, which the parser records again.
    /// Other strings are bare when they are names, and quoted otherwise.
    fn writeString(self: *Plan, out: *Out, text: []const u8) WriteError!void {
        var is_asset = false;
        for (self.def.asset_dependencies, self.dependency_used) |dependency, *used| {
            if (std.mem.eql(u8, dependency.uri, text)) {
                used.* = true;
                is_asset = true;
            }
        }
        for (self.extra_dependencies, self.extra_dependency_used) |dependency, *used| {
            if (std.mem.eql(u8, dependency.uri, text)) {
                used.* = true;
                is_asset = true;
            }
        }
        if (is_asset) {
            try out.bytes("@asset(");
            try writeQuoted(out, text);
            try out.bytes(")");
            return;
        }
        if (isName(text) and !isLiteralWord(text)) return out.bytes(text);
        try writeQuoted(out, text);
    }

    /// Returns the positions in `entity_order` whose parent is `parent`, or the roots for null.
    fn childRange(self: *const Plan, parent: ?[]const u8) Range {
        const key = parent orelse "";
        const nodes = self.nodes;
        var lo: usize = 0;
        var hi: usize = self.entity_order.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, parentKey(nodes[self.entity_order[mid]]), key) == .lt) lo = mid + 1 else hi = mid;
        }
        var end = lo;
        while (end < self.entity_order.len and std.mem.eql(u8, parentKey(nodes[self.entity_order[end]]), key)) end += 1;
        return .{ .start = lo, .end = end };
    }

    /// Returns the positions in `relation_order` whose source is `source`.
    fn relationRange(self: *const Plan, source: []const u8) Range {
        const relations = self.def.relations;
        var lo: usize = 0;
        var hi: usize = self.relation_order.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, relations[self.relation_order[mid]].source, source) == .lt) lo = mid + 1 else hi = mid;
        }
        var end = lo;
        while (end < self.relation_order.len and std.mem.eql(u8, relations[self.relation_order[end]].source, source)) end += 1;
        return .{ .start = lo, .end = end };
    }
};

fn definitionHasNodeNodes(nodes: []const Node, id: []const u8) bool {
    for (nodes) |node| if (std.mem.eql(u8, node.id, id)) return true;
    return false;
}

fn optionalTextEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// Half-open range of positions in one of the plan's orders.
const Range = struct {
    start: usize,
    end: usize,
};

/// Destination of one emit pass. A null buffer only counts the bytes, so the writer can check the
/// length before it touches the caller's memory.
const Out = struct {
    buffer: ?[]u8,
    len: usize = 0,

    fn bytes(self: *Out, text: []const u8) WriteError!void {
        if (self.buffer) |buffer| {
            if (text.len > buffer.len - self.len) return error.NoSpaceLeft;
            @memcpy(buffer[self.len..][0..text.len], text);
        }
        self.len += text.len;
    }

    fn byte(self: *Out, value: u8) WriteError!void {
        try self.bytes(&.{value});
    }

    fn indent(self: *Out, level: u32) WriteError!void {
        for (0..level) |_| try self.bytes("    ");
    }

    fn decimal(self: *Out, comptime T: type, value: T) WriteError!void {
        var digits: [24]u8 = undefined;
        const text = std.fmt.bufPrint(&digits, "{d}", .{value}) catch return error.InvalidValue;
        try self.bytes(text);
    }
};

/// Checks a value and prepares it for writing: fields are sorted by name, and a field name that the
/// lexer would not read as an identifier, a repeated field, a non-finite float, invalid UTF-8 or a
/// variant tag that the parser reads as a keyword is an error.
fn prepareValue(value: *ReflectValue) WriteError!void {
    switch (value.*) {
        .null, .boolean, .signed, .unsigned => {},
        .float => |number| if (!std.math.isFinite(number)) return error.InvalidValue,
        .string => |text| if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidValue,
        .array => |items| for (items) |*item| try prepareValue(item),
        .object => |fields| {
            for (fields) |field| {
                if (!isName(field.name)) return error.InvalidValue;
            }
            std.mem.sort(ObjectField, fields, {}, fieldLessThan);
            for (1..fields.len) |i| {
                if (std.mem.eql(u8, fields[i - 1].name, fields[i].name)) return error.InvalidValue;
            }
            for (fields) |*field| try prepareValue(&field.value);
        },
        .optional => |maybe| if (maybe) |inner| try prepareValue(inner),
        .tagged => |tagged| {
            // `some(...)` is the optional form, and `null`, `true` and `false` are literals.
            if (!isName(tagged.tag) or isLiteralWord(tagged.tag) or std.mem.eql(u8, tagged.tag, "some")) {
                return error.InvalidValue;
            }
            if (tagged.value) |inner| try prepareValue(inner);
        },
    }
}

fn normalizeError(err: anyerror) WriteError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidComponentValue;
}

fn writeKind(out: *Out, type_ref: TypeRef) WriteError!void {
    try out.bytes(type_ref.namespace);
    try out.byte('.');
    try out.bytes(type_ref.name);
    try out.byte('@');
    try out.decimal(u32, type_ref.version);
}

fn writeNodeId(out: *Out, id: []const u8) WriteError!void {
    if (isName(id)) return out.bytes(id);
    try writeQuoted(out, id);
}

/// Emits flattened include ids as slash-separated include paths when an explicit include alias owns the prefix.
fn writePatchNodePath(out: *Out, id: []const u8, includes: []const IncludeUse) WriteError!void {
    var matching: ?[]const u8 = null;
    for (includes) |include| {
        if (id.len <= include.alias.len or id[include.alias.len] != '.' or
            !std.mem.startsWith(u8, id, include.alias)) continue;
        if (matching == null or include.alias.len > matching.?.len) matching = include.alias;
    }
    const alias = matching orelse return writeNodeId(out, id);
    try writeNodeId(out, alias);
    var rest = id[alias.len + 1 ..];
    while (true) {
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse {
            try out.byte('/');
            try writeNodeId(out, rest);
            return;
        };
        try out.byte('/');
        try writeNodeId(out, rest[0..dot]);
        rest = rest[dot + 1 ..];
    }
}

/// Writes a string literal with the escapes that `zsn_lexer.decodeString` reads back.
fn writeQuoted(out: *Out, text: []const u8) WriteError!void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidValue;
    try out.byte('"');
    for (text) |byte| {
        switch (byte) {
            '"' => try out.bytes("\\\""),
            '\\' => try out.bytes("\\\\"),
            0x08 => try out.bytes("\\b"),
            0x0c => try out.bytes("\\f"),
            '\n' => try out.bytes("\\n"),
            '\r' => try out.bytes("\\r"),
            '\t' => try out.bytes("\\t"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                const digits = "0123456789abcdef";
                try out.bytes(&.{ '\\', 'u', '0', '0', digits[byte >> 4], digits[byte & 0xf] });
            },
            else => try out.byte(byte),
        }
    }
    try out.byte('"');
}

/// Writes the shortest decimal form of `number` that reads back exactly. The form always has a `.` or
/// an exponent, so an integral value such as `100` becomes `100.0` and stays a float token.
fn writeFloat(out: *Out, number: f64) WriteError!void {
    if (!std.math.isFinite(number)) return error.InvalidValue;
    var digits: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{number}) catch return error.InvalidValue;
    try out.bytes(text);
    if (std.mem.indexOfAny(u8, text, ".eE") == null) try out.bytes(".0");
}

/// Returns whether `kind` can be written so that the parser reads back the same namespace and name.
/// Its first namespace word must not be one of `reserved_first`, because the parser treats it as a keyword.
fn isKindWritable(kind: TypeRef, reserved_first: []const []const u8) bool {
    var segments = std.mem.splitScalar(u8, kind.namespace, '.');
    var first = true;
    while (segments.next()) |segment| {
        if (!isName(segment)) return false;
        if (first) {
            for (reserved_first) |word| {
                if (std.mem.eql(u8, segment, word)) return false;
            }
            first = false;
        }
    }
    return isName(kind.name);
}

/// Returns whether `text` is a NAME: `[A-Za-z_][A-Za-z0-9_]*`, the lexer's identifier.
fn isName(text: []const u8) bool {
    if (text.len == 0 or !isNameStart(text[0])) return false;
    for (text[1..]) |byte| {
        if (!isNameStart(byte) and !(byte >= '0' and byte <= '9')) return false;
    }
    return true;
}

fn isNameStart(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or byte == '_';
}

fn isLiteralWord(text: []const u8) bool {
    return std.mem.eql(u8, text, "null") or std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "false");
}

fn parentKey(node: Node) []const u8 {
    return node.parent orelse "";
}

fn entityLessThan(nodes: []const Node, a: usize, b: usize) bool {
    const by_parent = std.mem.order(u8, parentKey(nodes[a]), parentKey(nodes[b]));
    if (by_parent != .eq) return by_parent == .lt;
    return std.mem.lessThan(u8, nodes[a].id, nodes[b].id);
}

fn relationLessThan(relations: []const Relation, a: usize, b: usize) bool {
    const left = relations[a];
    const right = relations[b];
    const by_source = std.mem.order(u8, left.source, right.source);
    if (by_source != .eq) return by_source == .lt;
    if (!left.relation.eql(right.relation)) return left.relation.lessThan(right.relation);
    return std.mem.lessThan(u8, left.target, right.target);
}

fn componentLessThan(_: void, a: Component, b: Component) bool {
    return a.type_ref.lessThan(b.type_ref);
}

fn fieldLessThan(_: void, a: ObjectField, b: ObjectField) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}
