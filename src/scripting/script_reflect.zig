//! Reflection-backed script values (`scripting/script_reflect`, milestone A09.2).
//!
//! Connects `core/reflection` to the language-neutral API registry without giving scripts raw
//! pointers:
//! - DTO descriptors: `dtoRecordDescOf` builds a record descriptor for a reflected Zig struct that
//!   exposes only the fields named by a whitelist. An entry is a field name, a dotted path into
//!   nested records (`items.amount` exposes `amount` of each element of `items`), or `"*"`.
//!   Fields outside the whitelist are absent from the descriptor, so they never reach a script.
//! - Conversions: `reflectToValue` and `valueToReflect` move a `ReflectValue` tree to and from a
//!   script `Value`, guided by the descriptor. Depth and sizes use the `reflection.codec.Limits`
//!   defaults; the registry's `Limits` still bound registered descriptors and call values.
//!   Strings and collections are copied into the caller's arena.
//! - Property bindings: `propertyBindingPtrOf` lets a component expose reflected property paths such
//!   as `items.0.amount`. Reads copy a scalar leaf. Writes go through `patch.patchComponent`, so
//!   bounds and read-only policies are validated, and a failing write leaves the component unchanged.
//! - Snapshots: `snapshotOf` builds a typed query function whose rows are copies of the components.

const std = @import("std");
const engine = @import("engine");
const api = @import("script_api.zig");

const ReflectValue = engine.reflection.ReflectValue;
const native = engine.reflection.native;
const patch = engine.reflection.patch;
const codec_limits: engine.reflection.codec.Limits = .{};

/// Errors from converting between reflected values and script values.
pub const ConvertError = error{
    TypeMismatch,
    MissingField,
    UnknownVariant,
    OutOfRange,
    InvalidLength,
    DepthExceeded,
    LimitExceeded,
    UnsupportedType,
    OutOfMemory,
};

/// Declarations a registration batch needs for a DTO or snapshot. Register them with the function
/// that uses them, because the registry validates that every nested name resolves.
pub const Decls = struct {
    enums: []const *const api.EnumDesc = &.{},
    records: []const *const api.RecordDesc = &.{},
};

/// Result of `snapshotOf`: the declarations to register and the query function.
pub const Snapshot = struct {
    decls: Decls,
    function: api.FunctionDesc,
};

const wildcard = "*";

fn exposesField(comptime exposed: []const []const u8, comptime field: []const u8) bool {
    for (exposed) |entry| {
        if (std.mem.eql(u8, entry, wildcard) or std.mem.eql(u8, entry, field)) return true;
        if (entry.len > field.len and std.mem.startsWith(u8, entry, field) and entry[field.len] == '.') return true;
    }
    return false;
}

/// Whitelist that applies inside the nested field `field`: the entries below it, or everything when
/// the field itself is listed.
fn nestedExposure(comptime exposed: []const []const u8, comptime field: []const u8) []const []const u8 {
    var below: []const []const u8 = &.{};
    for (exposed) |entry| {
        if (std.mem.eql(u8, entry, wildcard) or std.mem.eql(u8, entry, field)) return &.{wildcard};
        if (entry.len > field.len and std.mem.startsWith(u8, entry, field) and entry[field.len] == '.') {
            below = below ++ &[_][]const u8{entry[field.len + 1 ..]};
        }
    }
    return below;
}

fn isVector(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => |a| a.child == f32 and a.len >= 2 and a.len <= 4,
        else => false,
    };
}

/// Script descriptor of the reflected type `T`, restricted by the whitelist `exposed`. Structs become
/// records that list only the whitelisted fields; optionals and fixed arrays are transparent or lists.
/// Scalars, enums and vectors use the same descriptors as the typed helpers in `script_api`.
pub fn dtoTypeDescOf(comptime T: type, comptime exposed: []const []const u8) api.TypeDesc {
    return switch (@typeInfo(T)) {
        .@"struct" => if (T == engine.EntityHandle) .entity else .{ .record = dtoRecordDescOf(T, exposed) },
        .optional => |o| .{ .optional = &struct {
            const inner = dtoTypeDescOf(o.child, exposed);
        }.inner },
        .array => |a| if (isVector(T)) api.typeDescOf(T) else .{ .list = &struct {
            const inner = dtoTypeDescOf(a.child, exposed);
        }.inner },
        .pointer => |p| if (p.child == u8) .string else .{ .list = &struct {
            const inner = dtoTypeDescOf(p.child, exposed);
        }.inner },
        else => api.typeDescOf(T),
    };
}

/// Record descriptor for the reflected struct `T` that exposes only the whitelisted fields. The record
/// is named after `T` in its `script_namespace`. Register it together with `dtoDeclsOf(T, exposed)`.
pub fn dtoRecordDescOf(comptime T: type, comptime exposed: []const []const u8) *const api.RecordDesc {
    return &struct {
        const fields = blk: {
            const info = @typeInfo(T).@"struct";
            var out: []const api.RecordField = &.{};
            for (info.field_names, info.field_types) |name, FieldT| {
                if (!exposesField(exposed, name)) continue;
                out = out ++ &[_]api.RecordField{.{ .name = name, .type = dtoTypeDescOf(FieldT, nestedExposure(exposed, name)) }};
            }
            break :blk out;
        };
        const desc = api.RecordDesc{ .namespace = api.namespaceOf(T), .name = api.shortName(T), .fields = fields };
    }.desc;
}

/// Every enum and record the DTO of `T` refers to, restricted by the same whitelist. Duplicates are
/// removed by qualified name, so the first descriptor for a name wins.
pub fn dtoDeclsOf(comptime T: type, comptime exposed: []const []const u8) Decls {
    return recordDecls(T, exposed);
}

fn recordDecls(comptime T: type, comptime exposed: []const []const u8) Decls {
    var out: Decls = .{ .records = &.{dtoRecordDescOf(T, exposed)} };
    const info = @typeInfo(T).@"struct";
    for (info.field_names, info.field_types) |name, FieldT| {
        if (exposesField(exposed, name)) out = mergeDecls(out, declsOfType(FieldT, nestedExposure(exposed, name)));
    }
    return out;
}

fn declsOfType(comptime T: type, comptime exposed: []const []const u8) Decls {
    return switch (@typeInfo(T)) {
        .@"struct" => if (T == engine.EntityHandle) .{} else recordDecls(T, exposed),
        .@"enum" => .{ .enums = &.{api.enumDescOf(T)} },
        .optional => |o| declsOfType(o.child, exposed),
        .array => |a| if (isVector(T)) .{} else declsOfType(a.child, exposed),
        .pointer => |p| if (p.child == u8) .{} else declsOfType(p.child, exposed),
        else => .{},
    };
}

fn mergeDecls(comptime a: Decls, comptime b: Decls) Decls {
    var out = a;
    for (b.enums) |e| {
        if (!containsEnum(out.enums, e)) out.enums = out.enums ++ &[_]*const api.EnumDesc{e};
    }
    for (b.records) |r| {
        if (!containsRecord(out.records, r)) out.records = out.records ++ &[_]*const api.RecordDesc{r};
    }
    return out;
}

fn containsEnum(list: []const *const api.EnumDesc, needle: *const api.EnumDesc) bool {
    for (list) |e| {
        if (std.mem.eql(u8, e.namespace, needle.namespace) and std.mem.eql(u8, e.name, needle.name)) return true;
    }
    return false;
}

fn containsRecord(list: []const *const api.RecordDesc, needle: *const api.RecordDesc) bool {
    for (list) |r| {
        if (std.mem.eql(u8, r.namespace, needle.namespace) and std.mem.eql(u8, r.name, needle.name)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------- ReflectValue conversions

fn findField(fields: []const ReflectValue.ObjectField, name: []const u8) ?*const ReflectValue {
    for (fields) |*field| {
        if (std.mem.eql(u8, field.name, name)) return &field.value;
    }
    return null;
}

fn floatsOf(comptime n: usize, rv: *const ReflectValue) ConvertError![n]f32 {
    const items = switch (rv.*) {
        .array => |list| list,
        else => return error.TypeMismatch,
    };
    if (items.len != n) return error.InvalidLength;
    var out: [n]f32 = undefined;
    for (items, 0..) |item, i| {
        out[i] = switch (item) {
            .float => |f| @as(f32, @floatCast(f)),
            .signed => |v| @as(f32, @floatFromInt(v)),
            .unsigned => |v| @as(f32, @floatFromInt(v)),
            else => return error.TypeMismatch,
        };
    }
    return out;
}

/// Converts `rv` to a script value shaped by the descriptor `t`. Only the fields that `t` names are
/// read, so extra fields in `rv` are never exposed. Fails with `MissingField` when a described field
/// is absent, `UnknownVariant` for an enum name the descriptor lacks, `OutOfRange` for an unsigned
/// value that does not fit, and the codec limits for depth, strings and element counts.
pub fn reflectToValue(arena: std.mem.Allocator, t: api.TypeDesc, rv: *const ReflectValue, depth: u32) ConvertError!api.Value {
    if (depth > codec_limits.max_depth) return error.DepthExceeded;
    switch (t) {
        .nil => return .nil,
        .boolean => {
            switch (rv.*) {
                .boolean => |b| return .{ .boolean = b },
                else => return error.TypeMismatch,
            }
        },
        .int => {
            switch (rv.*) {
                .signed => |v| return .{ .int = v },
                .unsigned => |v| return .{ .int = std.math.cast(i64, v) orelse return error.OutOfRange },
                else => return error.TypeMismatch,
            }
        },
        .float => {
            switch (rv.*) {
                .float => |f| return .{ .float = f },
                .signed => |v| return .{ .float = @floatFromInt(v) },
                .unsigned => |v| return .{ .float = @floatFromInt(v) },
                else => return error.TypeMismatch,
            }
        },
        .string => {
            const text = switch (rv.*) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            if (text.len > codec_limits.max_string_bytes) return error.LimitExceeded;
            return .{ .string = try arena.dupe(u8, text) };
        },
        .vec2 => return .{ .vec2 = try floatsOf(2, rv) },
        .vec3 => return .{ .vec3 = try floatsOf(3, rv) },
        .vec4 => return .{ .vec4 = try floatsOf(4, rv) },
        .enumeration => |d| {
            const name = switch (rv.*) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            for (d.members) |m| {
                if (std.mem.eql(u8, m.name, name)) return .{ .enumeration = m.value };
            }
            return error.UnknownVariant;
        },
        .list => |inner| {
            const items = switch (rv.*) {
                .array => |list| list,
                else => return error.TypeMismatch,
            };
            if (items.len > codec_limits.max_elements) return error.LimitExceeded;
            const out = try arena.alloc(api.Value, items.len);
            for (items, 0..) |*item, i| out[i] = try reflectToValue(arena, inner.*, item, depth + 1);
            return .{ .list = out };
        },
        .optional => |inner| {
            switch (rv.*) {
                .null => return .nil,
                .optional => |maybe| {
                    const child = maybe orelse return .nil;
                    return reflectToValue(arena, inner.*, child, depth + 1);
                },
                else => return error.TypeMismatch,
            }
        },
        .record => |d| {
            const fields = switch (rv.*) {
                .object => |list| list,
                else => return error.TypeMismatch,
            };
            const out = try arena.alloc(api.Value, d.fields.len);
            for (d.fields, 0..) |field, i| {
                const child = findField(fields, field.name) orelse return error.MissingField;
                out[i] = try reflectToValue(arena, field.type, child, depth + 1);
            }
            return .{ .record = out };
        },
        .entity, .any => return error.UnsupportedType,
    }
}

fn vectorValue(arena: std.mem.Allocator, a: anytype) ConvertError!ReflectValue {
    const out = try arena.alloc(ReflectValue, a.len);
    for (a, 0..) |x, i| out[i] = .{ .float = x };
    return .{ .array = out };
}

/// Converts a script value to a reflected value shaped by the descriptor `t`, copying strings and
/// collections into `arena`. A record must supply every described field, in order. An enumeration
/// accepts a member name or a member value, and the result always carries the member name.
pub fn valueToReflect(arena: std.mem.Allocator, t: api.TypeDesc, value: api.Value, depth: u32) ConvertError!ReflectValue {
    if (depth > codec_limits.max_depth) return error.DepthExceeded;
    switch (t) {
        .nil => return .null,
        .boolean => {
            switch (value) {
                .boolean => |b| return .{ .boolean = b },
                else => return error.TypeMismatch,
            }
        },
        .int => {
            switch (value) {
                .int => |i| return .{ .signed = i },
                else => return error.TypeMismatch,
            }
        },
        .float => {
            switch (value) {
                .float => |f| return .{ .float = f },
                .int => |i| return .{ .float = @floatFromInt(i) },
                else => return error.TypeMismatch,
            }
        },
        .string => {
            switch (value) {
                .string => |s| {
                    if (s.len > codec_limits.max_string_bytes) return error.LimitExceeded;
                    return .{ .string = try arena.dupe(u8, s) };
                },
                else => return error.TypeMismatch,
            }
        },
        .vec2 => {
            switch (value) {
                .vec2 => |a| return vectorValue(arena, a),
                else => return error.TypeMismatch,
            }
        },
        .vec3 => {
            switch (value) {
                .vec3 => |a| return vectorValue(arena, a),
                else => return error.TypeMismatch,
            }
        },
        .vec4 => {
            switch (value) {
                .vec4 => |a| return vectorValue(arena, a),
                else => return error.TypeMismatch,
            }
        },
        .enumeration => |d| {
            switch (value) {
                .string => |name| {
                    for (d.members) |m| {
                        if (std.mem.eql(u8, m.name, name)) return .{ .string = try arena.dupe(u8, m.name) };
                    }
                    return error.UnknownVariant;
                },
                .enumeration => |n| {
                    for (d.members) |m| {
                        if (m.value == n) return .{ .string = try arena.dupe(u8, m.name) };
                    }
                    return error.UnknownVariant;
                },
                else => return error.TypeMismatch,
            }
        },
        .list => |inner| {
            const items = switch (value) {
                .list => |l| l,
                else => return error.TypeMismatch,
            };
            if (items.len > codec_limits.max_elements) return error.LimitExceeded;
            const out = try arena.alloc(ReflectValue, items.len);
            for (items, 0..) |item, i| out[i] = try valueToReflect(arena, inner.*, item, depth + 1);
            return .{ .array = out };
        },
        .optional => |inner| {
            switch (value) {
                .nil => return .{ .optional = null },
                else => {
                    const child = try arena.create(ReflectValue);
                    child.* = try valueToReflect(arena, inner.*, value, depth + 1);
                    return .{ .optional = child };
                },
            }
        },
        .record => |d| {
            const items = switch (value) {
                .record => |l| l,
                else => return error.TypeMismatch,
            };
            if (items.len != d.fields.len) return error.InvalidLength;
            const fields = try arena.alloc(ReflectValue.ObjectField, d.fields.len);
            for (d.fields, items, 0..) |field, item, i| {
                fields[i] = .{
                    .name = try arena.dupe(u8, field.name),
                    .value = try valueToReflect(arena, field.type, item, depth + 1),
                };
            }
            return .{ .object = fields };
        },
        .entity, .any => return error.UnsupportedType,
    }
}

// ---------------------------------------------------------------------- property bindings

/// Copies a scalar leaf into a script value. Structs, arrays and tagged unions are not scalars and
/// must be addressed field by field.
fn leafToValue(leaf: *const ReflectValue) anyerror!api.Value {
    return switch (leaf.*) {
        .null => .nil,
        .boolean => |b| .{ .boolean = b },
        .signed => |v| .{ .int = v },
        .unsigned => |v| .{ .int = std.math.cast(i64, v) orelse return error.OutOfRange },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
        .optional => |maybe| if (maybe) |child| leafToValue(child) else .nil,
        .array, .object, .tagged => error.UnsupportedPropertyType,
    };
}

/// Shapes a script value as the leaf of `desc`. Enumerations take member names. Unsupported
/// descriptors (structs, arrays, tagged unions) fail with `UnsupportedPropertyType`.
fn valueToLeaf(arena: std.mem.Allocator, desc: *const native.TypeDescriptor, value: api.Value) anyerror!ReflectValue {
    return switch (desc.kind) {
        .boolean => switch (value) {
            .boolean => |b| .{ .boolean = b },
            else => error.TypeMismatch,
        },
        .signed => switch (value) {
            .int => |i| .{ .signed = i },
            else => error.TypeMismatch,
        },
        .unsigned => switch (value) {
            .int => |i| .{ .unsigned = std.math.cast(u64, i) orelse return error.OutOfRange },
            else => error.TypeMismatch,
        },
        .float => switch (value) {
            .float => |f| .{ .float = f },
            .int => |i| .{ .float = @floatFromInt(i) },
            else => error.TypeMismatch,
        },
        .enumeration => switch (value) {
            .string => |name| .{ .string = try arena.dupe(u8, name) },
            else => error.TypeMismatch,
        },
        .optional => switch (value) {
            .nil => .{ .optional = null },
            else => blk: {
                const child = try arena.create(ReflectValue);
                child.* = try valueToLeaf(arena, desc.child.?, value);
                break :blk .{ .optional = child };
            },
        },
        else => error.UnsupportedPropertyType,
    };
}

/// The entries of `exposed` whose last named field the reflected type `T` marks `read_only` in its
/// `pub const reflection` metadata. Index and `*` segments are skipped while walking into arrays and
/// pointers, so `items.amount` is read-only when `Item.amount` is.
fn readOnlyEntries(comptime T: type, comptime exposed: []const []const u8) []const []const u8 {
    comptime {
        var out: []const []const u8 = &.{};
        for (exposed) |entry| {
            if (readOnlyPath(T, entry)) out = out ++ &[_][]const u8{entry};
        }
        return out;
    }
}

fn readOnlyPath(comptime T: type, comptime path: []const u8) bool {
    comptime {
        var current: type = T;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |segment| {
            current = unwrapContainer(current);
            if (isIndexSegment(segment)) continue;
            if (@typeInfo(current) != .@"struct") return false;
            if (it.peek() == null) return fieldReadOnly(current, segment);
            if (!@hasField(current, segment)) return false;
            current = @FieldType(current, segment);
        }
        return false;
    }
}

fn unwrapContainer(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .array => |a| a.child,
        .pointer => |p| p.child,
        .optional => |o| o.child,
        else => T,
    };
}

fn isIndexSegment(comptime segment: []const u8) bool {
    if (std.mem.eql(u8, segment, wildcard)) return true;
    if (segment.len == 0) return false;
    for (segment) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn fieldReadOnly(comptime T: type, comptime name: []const u8) bool {
    comptime {
        if (!@hasDecl(T, "reflection")) return false;
        const meta = T.reflection;
        if (!@hasField(@TypeOf(meta), "fields")) return false;
        const fields = meta.fields;
        if (!@hasField(@TypeOf(fields), name)) return false;
        const field = @field(fields, name);
        if (!@hasField(@TypeOf(field), "read_only")) return false;
        return field.read_only;
    }
}

/// Property binding for component `T`. Reads resolve `path` on a copy of the component through
/// `ReflectValue.getPath`. Writes resolve it with `patch.resolve` and apply it with `patch.patchExposedComponent`,
/// so a type with a managed adapter is refused as read-only. `exposed` is the whitelist of paths scripts may
/// address (see `api.pathExposed`).
pub fn propertyBindingOf(comptime T: type, comptime exposed: []const []const u8) api.PropertyBinding {
    return .{
        .exposed = exposed,
        .read_only = readOnlyEntries(T, exposed),
        .read = struct {
            fn read(arena: std.mem.Allocator, world: *engine.World, entity: engine.EntityHandle, path: []const u8) anyerror!api.Value {
                const component = world.getConst(entity, T) orelse return error.ComponentNotFound;
                const tree = try native.toValue(T, arena, component.*);
                const leaf = tree.getPath(path) orelse return error.PropertyNotFound;
                return leafToValue(leaf);
            }
        }.read,
        .write = struct {
            fn write(arena: std.mem.Allocator, world: *engine.World, entity: engine.EntityHandle, path: []const u8, value: api.Value) anyerror!void {
                const access = try patch.resolve(native.describe(T), path);
                if (access.read_only) return error.ReadOnlyField;
                const leaf = try valueToLeaf(arena, access.type_desc, value);
                patch.patchExposedComponent(arena, world, entity, T, &.{.{ .path = path, .value = leaf }}) catch |err| switch (err) {
                    error.NotEditable, error.TransientField => return error.ReadOnlyField,
                    else => return err,
                };
            }
        }.write,
    };
}

/// Static storage for `propertyBindingOf(T, exposed)`, ready to assign to `ComponentDesc.property`.
pub fn propertyBindingPtrOf(comptime T: type, comptime exposed: []const []const u8) *const api.PropertyBinding {
    return &struct {
        const binding = propertyBindingOf(T, exposed);
    }.binding;
}

// ---------------------------------------------------------------------- typed snapshots

fn rowRecordOf(comptime T: type, comptime namespace: []const u8, comptime exposed: []const []const u8) *const api.RecordDesc {
    return &struct {
        const fields = [_]api.RecordField{
            .{ .name = "entity", .type = .entity },
            .{ .name = "value", .type = dtoTypeDescOf(T, exposed) },
        };
        const desc = api.RecordDesc{ .namespace = namespace, .name = api.shortName(T) ++ "Row", .fields = &fields };
    }.desc;
}

fn snapshotHandlerOf(comptime T: type, comptime exposed: []const []const u8) api.Handler {
    return struct {
        fn run(ctx: *api.CallContext, _: []const api.Value) api.HandlerError!api.Value {
            const record = dtoRecordDescOf(T, exposed);
            var query = ctx.app.world.query(.{ .read = .{T} }) catch |err|
                return ctx.fail(.handler_failed, "snapshot query failed: {s}", .{@errorName(err)});
            defer query.deinit();

            var rows: std.ArrayList(api.Value) = .empty;
            while (query.next()) |row| {
                if (rows.items.len >= ctx.registry.limits.max_list_len) {
                    return ctx.fail(.out_of_bounds, "snapshot exceeds {d} rows", .{ctx.registry.limits.max_list_len});
                }
                // The row is copied out of the World: the snapshot never holds a pointer into it.
                const tree = native.toValue(T, ctx.arena, row.read(T).*) catch |err|
                    return ctx.fail(.handler_failed, "snapshot conversion failed: {s}", .{@errorName(err)});
                const value = reflectToValue(ctx.arena, .{ .record = record }, &tree, 0) catch |err|
                    return ctx.fail(.handler_failed, "snapshot conversion failed: {s}", .{@errorName(err)});
                const pair = ctx.arena.alloc(api.Value, 2) catch return error.OutOfMemory;
                pair[0] = .{ .entity = row.entity.toU64() };
                pair[1] = value;
                rows.append(ctx.arena, .{ .record = pair }) catch return error.OutOfMemory;
            }
            return .{ .list = rows.items };
        }
    }.run;
}

/// Builds a read function `namespace.name()` that returns `list<{entity, value}>`, one row per entity
/// that holds `T`, where `value` is the whitelisted DTO of the component. Rows are copies, and the
/// result is bounded by the registry's `limits.max_list_len`: a larger result fails with `out_of_bounds`.
/// Register `snapshot.decls` and `snapshot.function` in one batch.
pub fn snapshotOf(comptime T: type, comptime namespace: []const u8, comptime name: []const u8, comptime exposed: []const []const u8) Snapshot {
    const row = rowRecordOf(T, namespace, exposed);
    return .{
        .decls = mergeDecls(recordDecls(T, exposed), .{ .records = &.{row} }),
        .function = .{
            .namespace = namespace,
            .name = name,
            .doc = "Copies one row per entity that holds the component.",
            .returns = .{ .list = &struct {
                const inner: api.TypeDesc = .{ .record = row };
            }.inner },
            .access = .read,
            .handler = snapshotHandlerOf(T, exposed),
        },
    };
}
