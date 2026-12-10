//! JSON authoring format for prefabs and overrides (`std.json`, no external dependencies).
//!
//! ```json
//! { "asset_dependencies": ["project://models/guard.glb", "project://materials/iron.mat"],
//!   "entities": [
//!     { "id": "guard", "components": { "game.Stats": { "hp": 150, "armor": 2.5 } } },
//!     { "id": "sword", "parent": "guard", "components": { "game.Pose": { "pos": [0, 1, 0] } } } ] }
//! ```
//!
//! Document contract:
//! - Root keys are `entities` (required array) and `asset_dependencies` (optional array of asset URIs). Entity keys are
//!   `id` (required), `parent` (optional) and `components` (optional object). Override keys are `entity`, `component`,
//!   `field` and `value`, all required. Any other key is `error.UnknownKey`; it is never ignored.
//! - Component keys are `namespace.name` of a schema registered in the `TypeRegistry`. Values are built against the
//!   *latest* registered version, so authoring files always target the current schema while stored and cooked data go
//!   through migrations.
//! - Defaults: a field that the document omits takes the schema's declared default, applied by
//!   `TypeRegistry.initializeComponentBytes`. A field with no declared default is zero. A value written in the document,
//!   zero included, is always kept.
//! - Strictness: unknown component types, unknown fields, wrong value types, numbers outside the field's range or not
//!   finite, and strings longer than 64 bytes for a `fixed_str64` field are errors.
//! - `prefab` metadata is rejected with `error.UnsupportedPrefabMetadata`. A prefab is identified by the name it is stored
//!   under in a `PrefabLibrary`, so an identifier inside the document would be a second, unvalidated name with no contract.
//!   Remove the table; it is not ignored.
//! - Nested prefabs are not part of this format yet. Build them with `Prefab.addNested` (see `prefab.zig`).
//!
//! Error messages: an error set cannot name the field that failed. The `...Diagnostic` entry points fill a `Diagnostic`
//! with a message such as `field "hp" of component "game.Stats" on entity "guard": expected i32_t`. The plain entry points
//! discard that message.
//!
//! Migration of zero-default documents: before defaults were applied, every component started as zero bytes, so an
//! omitted field loaded as zero. Those documents still load and are not rejected, because the loader cannot tell an old
//! document from a new one. Their meaning changes only for an omitted field whose schema declares a non-zero default: it now
//! loads as that default. To keep the old value, write the field explicitly (for example `"armor": 0`). Fields without a
//! declared default still load as zero. `tests/fixtures/legacy_zero_default.json` pins both cases.
//!
//! Other syntaxes (TOML, editor formats) can feed the same `Prefab` API from their own adapters.

const std = @import("std");
const engine = @import("engine");
const prefab_mod = @import("prefab.zig");

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const FieldType = engine.reflection.FieldType;
const FieldValue = engine.reflection.FieldValue;

/// Byte capacity of a `fixed_str64` field.
const fixed_str_capacity = 64;

/// Names the entity, component, field, or override that a rejected document failed on. Filled by the
/// `...Diagnostic` entry points; the plain entry points discard it.
pub const Diagnostic = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    /// Message for the last failure, valid while this `Diagnostic` lives. Empty when nothing failed.
    pub fn message(self: *const Diagnostic) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        // A message longer than the buffer is truncated rather than dropped: its start names the failing item.
        self.len = if (std.fmt.bufPrint(&self.buf, fmt, args)) |text| text.len else |_| self.buf.len;
    }
};

fn numberAsF64(v: Value) !f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch error.InvalidFieldValue,
        else => error.InvalidFieldValue,
    };
}

fn intInRange(comptime T: type, v: Value) !T {
    return switch (v) {
        .integer => |i| std.math.cast(T, i) orelse error.InvalidFieldValue,
        else => error.InvalidFieldValue,
    };
}

/// Converts a JSON number to a finite float of type `T`. A value beyond the range of `T` is rejected instead of
/// being rounded to infinity.
fn finiteFloat(comptime T: type, v: Value) !T {
    const f = try numberAsF64(v);
    if (!std.math.isFinite(f) or @abs(f) > std.math.floatMax(T)) return error.InvalidFieldValue;
    return @floatCast(f);
}

fn vecOf(comptime N: usize, v: Value) ![N]f32 {
    const arr = switch (v) {
        .array => |a| a,
        else => return error.InvalidFieldValue,
    };
    if (arr.items.len != N) return error.InvalidFieldValue;
    var out: [N]f32 = undefined;
    for (arr.items, 0..) |item, i| out[i] = try finiteFloat(f32, item);
    return out;
}

/// Converts a JSON value into a `FieldValue` of the declared field type. Returns `error.InvalidFieldValue` for a wrong JSON
/// type, a number outside the field's range or not finite, or a string longer than 64 bytes.
pub fn fieldValueFromJson(ft: FieldType, v: Value) !FieldValue {
    return switch (ft) {
        .bool_t => switch (v) {
            .bool => |b| .{ .bool_t = b },
            else => error.InvalidFieldValue,
        },
        .i32_t => .{ .i32_t = try intInRange(i32, v) },
        .i64_t => .{ .i64_t = try intInRange(i64, v) },
        .u32_t => .{ .u32_t = try intInRange(u32, v) },
        .u64_t => .{ .u64_t = try intInRange(u64, v) },
        .f32_t => .{ .f32_t = try finiteFloat(f32, v) },
        .f64_t => .{ .f64_t = try finiteFloat(f64, v) },
        .vec2_t => .{ .vec2_t = try vecOf(2, v) },
        .vec3_t => .{ .vec3_t = try vecOf(3, v) },
        .vec4_t => .{ .vec4_t = try vecOf(4, v) },
        .enum_u32_t => .{ .enum_u32_t = try intInRange(u32, v) },
        .entity_ref_t => return error.InvalidFieldValue,
        .asset_ref_t => .{ .asset_ref_t = try intInRange(u64, v) },
        .fixed_str64_t => switch (v) {
            .string => |s| blk: {
                // Rejected rather than truncated: a silently shortened authored value would load as different data.
                if (s.len > fixed_str_capacity) return error.InvalidFieldValue;
                var buf: [fixed_str_capacity]u8 = @splat(0);
                @memcpy(buf[0..s.len], s);
                break :blk .{ .fixed_str64_t = buf };
            },
            else => error.InvalidFieldValue,
        },
    };
}

fn splitTypeName(full: []const u8) !struct { ns: []const u8, name: []const u8 } {
    const dot = std.mem.lastIndexOfScalar(u8, full, '.') orelse return error.UnknownComponentType;
    if (dot == 0 or dot + 1 >= full.len) return error.UnknownComponentType;
    return .{ .ns = full[0..dot], .name = full[dot + 1 ..] };
}

fn fieldType(schema: engine.ComponentSchema, field: []const u8) ?FieldType {
    for (schema.fields) |f| {
        if (std.mem.eql(u8, f.name, field)) return f.field_type;
    }
    return null;
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// Returns the first key of `obj` that is not in `allowed`, or null when every key is allowed.
fn firstUnknownKey(obj: ObjectMap, allowed: []const []const u8) ?[]const u8 {
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (!containsName(allowed, entry.key_ptr.*)) return entry.key_ptr.*;
    }
    return null;
}

/// Records why a field value was rejected, naming the field, its component, and the entity that owns it.
fn reportFieldValue(diag: *Diagnostic, ft: FieldType, field: []const u8, component: []const u8, entity: []const u8) void {
    const expected: []const u8 = switch (ft) {
        .fixed_str64_t => "a string of at most 64 bytes",
        else => @tagName(ft),
    };
    diag.set("field \"{s}\" of component \"{s}\" on entity \"{s}\": expected {s}", .{ field, component, entity, expected });
}

/// Parses a prefab document. The returned `Prefab` owns its data; `text` may be freed afterwards.
/// Errors carry no message; use `parsePrefabDiagnostic` to learn which entity, component, or field failed.
pub fn parsePrefab(allocator: std.mem.Allocator, types: *const engine.TypeRegistry, text: []const u8) !prefab_mod.Prefab {
    var diag: Diagnostic = .{};
    return parsePrefabDiagnostic(allocator, types, text, &diag);
}

/// `parsePrefab` that also records, in `diag`, the entity, component, or field that failed.
pub fn parsePrefabDiagnostic(allocator: std.mem.Allocator, types: *const engine.TypeRegistry, text: []const u8, diag: *Diagnostic) !prefab_mod.Prefab {
    var parsed = std.json.parseFromSlice(Value, allocator, text, .{}) catch |err| {
        diag.set("malformed JSON: {s}", .{@errorName(err)});
        return err;
    };
    defer parsed.deinit();
    return parsePrefabValueDiagnostic(allocator, types, parsed.value, diag);
}

/// Builds a `Prefab` from an already-parsed document tree with the layout described above.
/// Adapters for other syntaxes (e.g. TOML) convert their tree to `std.json.Value` and call this.
pub fn parsePrefabValue(allocator: std.mem.Allocator, types: *const engine.TypeRegistry, doc: Value) !prefab_mod.Prefab {
    var diag: Diagnostic = .{};
    return parsePrefabValueDiagnostic(allocator, types, doc, &diag);
}

/// `parsePrefabValue` that also records, in `diag`, the entity, component, or field that failed.
pub fn parsePrefabValueDiagnostic(allocator: std.mem.Allocator, types: *const engine.TypeRegistry, doc: Value, diag: *Diagnostic) !prefab_mod.Prefab {
    const root = switch (doc) {
        .object => |o| o,
        else => {
            diag.set("document must be a JSON object", .{});
            return error.InvalidDocument;
        },
    };
    if (root.get("prefab") != null) {
        diag.set("\"prefab\" metadata is not supported: a prefab is identified by the name it is stored under", .{});
        return error.UnsupportedPrefabMetadata;
    }
    const entities = switch (root.get("entities") orelse return error.InvalidDocument) {
        .array => |a| a,
        else => return error.InvalidDocument,
    };
    if (firstUnknownKey(root, &.{ "entities", "asset_dependencies" })) |key| {
        diag.set("unknown key \"{s}\" in document", .{key});
        return error.UnknownKey;
    }

    var pf = prefab_mod.Prefab.init(allocator);
    errdefer pf.deinit();

    if (root.get("asset_dependencies")) |dependencies_value| {
        const dependencies = switch (dependencies_value) {
            .array => |array| array,
            else => return error.InvalidDocument,
        };
        for (dependencies.items) |dependency_value| {
            const uri = switch (dependency_value) {
                .string => |value| value,
                else => return error.InvalidDocument,
            };
            pf.addAssetDependency(uri) catch |err| {
                diag.set("asset dependency \"{s}\": {s}", .{ uri, @errorName(err) });
                return err;
            };
        }
    }

    for (entities.items) |entity_value| {
        const eo = switch (entity_value) {
            .object => |o| o,
            else => {
                diag.set("every entry of \"entities\" must be an object", .{});
                return error.InvalidDocument;
            },
        };
        const id = switch (eo.get("id") orelse return error.InvalidDocument) {
            .string => |s| s,
            else => return error.InvalidDocument,
        };
        if (firstUnknownKey(eo, &.{ "id", "parent", "components" })) |key| {
            diag.set("unknown key \"{s}\" in entity \"{s}\"", .{ key, id });
            return error.UnknownKey;
        }
        const parent: ?[]const u8 = if (eo.get("parent")) |pv| switch (pv) {
            .string => |s| s,
            .null => null,
            else => return error.InvalidDocument,
        } else null;
        pf.addEntity(id, parent) catch |err| {
            diag.set("entity \"{s}\": {s}", .{ id, @errorName(err) });
            return err;
        };

        const comps_value = eo.get("components") orelse continue;
        const comps = switch (comps_value) {
            .object => |o| o,
            else => {
                diag.set("\"components\" of entity \"{s}\" must be an object", .{id});
                return error.InvalidDocument;
            },
        };
        var it = comps.iterator();
        while (it.next()) |entry| {
            try addComponentFromJson(allocator, types, &pf, id, entry.key_ptr.*, entry.value_ptr.*, diag);
        }
    }
    return pf;
}

/// Decodes one component object of an entity and attaches it. Fields the object omits take their declared defaults.
fn addComponentFromJson(
    allocator: std.mem.Allocator,
    types: *const engine.TypeRegistry,
    pf: *prefab_mod.Prefab,
    entity: []const u8,
    component: []const u8,
    fields_value: Value,
    diag: *Diagnostic,
) !void {
    const tn = splitTypeName(component) catch {
        diag.set("component \"{s}\" on entity \"{s}\" must be named namespace.name", .{ component, entity });
        return error.UnknownComponentType;
    };
    const schema = types.getLatest(tn.ns, tn.name) orelse {
        diag.set("unknown component type \"{s}\" on entity \"{s}\"", .{ component, entity });
        return error.UnknownComponentType;
    };
    const fields = switch (fields_value) {
        .object => |o| o,
        else => {
            diag.set("component \"{s}\" on entity \"{s}\" must be an object of fields", .{ component, entity });
            return error.InvalidDocument;
        },
    };
    const bytes = try allocator.alloc(u8, schema.byte_size);
    defer allocator.free(bytes);
    try engine.TypeRegistry.initializeComponentBytes(schema, bytes);
    var it = fields.iterator();
    while (it.next()) |entry| {
        const field = entry.key_ptr.*;
        const ft = fieldType(schema, field) orelse {
            diag.set("unknown field \"{s}\" in component \"{s}\" on entity \"{s}\"", .{ field, component, entity });
            return error.UnknownField;
        };
        const value = fieldValueFromJson(ft, entry.value_ptr.*) catch |err| {
            reportFieldValue(diag, ft, field, component, entity);
            return err;
        };
        try engine.TypeRegistry.setField(schema, bytes, field, value);
    }
    try pf.addComponent(entity, schema, bytes);
}

/// Parses an overrides array: `[{"entity":"guard","component":"game.Stats","field":"hp","value":250}]`.
/// Strings in the result are owned by `arena`.
pub fn parseOverrides(arena: std.mem.Allocator, types: *const engine.TypeRegistry, text: []const u8) ![]const prefab_mod.Override {
    var diag: Diagnostic = .{};
    return parseOverridesDiagnostic(arena, types, text, &diag);
}

/// `parseOverrides` that also records, in `diag`, the override index and the field that failed.
pub fn parseOverridesDiagnostic(arena: std.mem.Allocator, types: *const engine.TypeRegistry, text: []const u8, diag: *Diagnostic) ![]const prefab_mod.Override {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| {
        diag.set("malformed JSON: {s}", .{@errorName(err)});
        return err;
    };
    const arr = switch (parsed) {
        .array => |a| a,
        else => {
            diag.set("overrides must be a JSON array", .{});
            return error.InvalidDocument;
        },
    };
    const out = try arena.alloc(prefab_mod.Override, arr.items.len);
    for (arr.items, 0..) |item, index| {
        const o = switch (item) {
            .object => |x| x,
            else => {
                diag.set("override {d} must be an object", .{index});
                return error.InvalidDocument;
            },
        };
        if (firstUnknownKey(o, &.{ "entity", "component", "field", "value" })) |key| {
            diag.set("unknown key \"{s}\" in override {d}", .{ key, index });
            return error.UnknownKey;
        }
        const entity = try requiredString(o, "entity", index, diag);
        const component = try requiredString(o, "component", index, diag);
        const field = try requiredString(o, "field", index, diag);
        const tn = splitTypeName(component) catch {
            diag.set("override {d}: component \"{s}\" must be named namespace.name", .{ index, component });
            return error.UnknownComponentType;
        };
        const schema = types.getLatest(tn.ns, tn.name) orelse {
            diag.set("override {d}: unknown component type \"{s}\"", .{ index, component });
            return error.UnknownComponentType;
        };
        const ft = fieldType(schema, field) orelse {
            diag.set("override {d}: unknown field \"{s}\" in component \"{s}\"", .{ index, field, component });
            return error.UnknownField;
        };
        const raw = o.get("value") orelse {
            diag.set("override {d} has no \"value\"", .{index});
            return error.InvalidDocument;
        };
        const value = fieldValueFromJson(ft, raw) catch |err| {
            reportFieldValue(diag, ft, field, component, entity);
            return err;
        };
        out[index] = .{ .local_id = entity, .stable_id = schema.stable_id, .field = field, .value = value };
    }
    return out;
}

fn requiredString(obj: ObjectMap, key: []const u8, index: usize, diag: *Diagnostic) ![]const u8 {
    const value = obj.get(key) orelse {
        diag.set("override {d} has no \"{s}\"", .{ index, key });
        return error.InvalidDocument;
    };
    return switch (value) {
        .string => |s| s,
        else => {
            diag.set("override {d}: \"{s}\" must be a string", .{ index, key });
            return error.InvalidDocument;
        },
    };
}
