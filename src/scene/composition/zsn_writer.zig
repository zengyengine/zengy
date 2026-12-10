//! Canonical writer for ZSN, the textual scene notation (A06.4). It turns a `Definition` into ZSN
//! version 1 text that `zsn.parse` reads back to a definition with the same fingerprint.
//!
//! The output is canonical, so one definition always gives the same bytes:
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
//! The definition is flat: includes and nested field patches are already applied, and the IR keeps no patch
//! records. A nested patched field is therefore written as an ordinary nested value of its component, and an
//! included entity as an ordinary entity under its parent. The writer never prints `include` or `patch`, which
//! keeps every output in version 1.
//!
//! Deferred: emitting nested patch records. Writing them would need the IR to keep patch and include records,
//! a redesign of the composition IR that is outside the A06 batch that added nested field paths. Until then a
//! round trip is checked by fingerprint, and the nested values it prints are ordinary values.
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
    /// A scene, node, kind, field or variant name, a string, a number or an asset dependency cannot be
    /// written so that `zsn.parse` reads back the same definition.
    InvalidValue,
};

/// Options of the writer.
pub const Options = struct {
    /// Bounds that the written document must satisfy. With the same limits, `zsn.parse` accepts the output.
    limits: zsn.Limits = .{},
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
    var plan = try Plan.init(arena.allocator(), catalog, def, options.limits);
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
    var plan = try Plan.init(arena.allocator(), catalog, def, options.limits);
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

/// Everything the writer needs, computed once. Values are normalized and checked in `init`, so the
/// two emit passes (measure, then write) only fail on length.
const Plan = struct {
    def: *const Definition,
    limits: zsn.Limits,
    /// Node indexes ordered by (parent id, node id). Roots have no parent, so they sort first.
    entity_order: []usize,
    /// Relation indexes ordered by (source id, kind, target id).
    relation_order: []usize,
    /// Normalized components of each node, indexed like `def.nodes`, each list ordered by kind.
    components: []const []const Component,
    /// Set for each asset dependency once a component string names it in the current pass.
    dependency_used: []bool,

    fn init(
        arena: std.mem.Allocator,
        catalog: *const binding.Catalog,
        def: *const Definition,
        limits: zsn.Limits,
    ) WriteError!Plan {
        try validate.checkDefinition(arena, def.structure(), catalog, null);
        if (!isName(def.name)) return error.InvalidValue;
        if (def.nodes.len > limits.max_nodes) return error.LimitExceeded;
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

        const components = try arena.alloc([]const Component, def.nodes.len);
        for (def.nodes, components) |node, *slot| {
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

        const entity_order = try arena.alloc(usize, def.nodes.len);
        for (entity_order, 0..) |*slot, i| slot.* = i;
        std.mem.sort(usize, entity_order, def.nodes, entityLessThan);

        const relation_order = try arena.alloc(usize, def.relations.len);
        for (relation_order, 0..) |*slot, i| slot.* = i;
        std.mem.sort(usize, relation_order, def.relations, relationLessThan);

        const used = try arena.alloc(bool, def.asset_dependencies.len);
        @memset(used, false);

        return .{
            .def = def,
            .limits = limits,
            .entity_order = entity_order,
            .relation_order = relation_order,
            .components = components,
            .dependency_used = used,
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
        try out.bytes("zsn ");
        try out.decimal(u32, zsn.version_1);
        try out.bytes(";\nscene ");
        try out.bytes(self.def.name);
        const roots = self.childRange(null);
        if (roots.start == roots.end) {
            try out.bytes(" {}\n");
        } else {
            try out.bytes(" {\n");
            for (self.entity_order[roots.start..roots.end]) |index| try self.writeEntity(out, index, 1);
            try out.bytes("}\n");
        }
        for (self.dependency_used) |used| {
            if (!used) return error.UnsupportedFeature;
        }
    }

    /// Writes one entity at `depth` (top-level entities have depth 1). The depth checks mirror the
    /// parser: an entity needs `depth <= max_nesting`, its components need `depth + 1`, and a field
    /// value needs `depth + 2`.
    fn writeEntity(self: *Plan, out: *Out, index: usize, depth: u32) WriteError!void {
        if (depth > self.limits.max_nesting) return error.NestingTooDeep;
        const node = self.def.nodes[index];
        const components = self.components[index];
        const relations = self.relationRange(node.id);
        const children = self.childRange(node.id);
        const members = components.len + (relations.end - relations.start) + (children.end - children.start);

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
        for (self.entity_order[children.start..children.end]) |child| {
            try self.writeEntity(out, child, depth + 1);
        }
        try out.indent(depth);
        try out.bytes("}\n");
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
        for (self.def.asset_dependencies, self.dependency_used) |dependency, *used| {
            if (std.mem.eql(u8, dependency.uri, text)) {
                used.* = true;
                try out.bytes("@asset(");
                try writeQuoted(out, text);
                try out.bytes(")");
                return;
            }
        }
        if (isName(text) and !isLiteralWord(text)) return out.bytes(text);
        try writeQuoted(out, text);
    }

    /// Returns the positions in `entity_order` whose parent is `parent`, or the roots for null.
    fn childRange(self: *const Plan, parent: ?[]const u8) Range {
        const key = parent orelse "";
        const nodes = self.def.nodes;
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
