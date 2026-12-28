//! Comptime reflection of native Zig value types (`core/reflection/native`, milestone A01).
//!
//! A native type is declared once. `describe` derives a recursive, static `TypeDescriptor` from
//! `@typeInfo`, `toValue` and `fromValue` convert between the Zig value and the dynamic
//! `ReflectValue` tree, and `validate` enforces declared numeric bounds. Only value types are
//! accepted: pointers, slices, functions, allocators, GPU/OS handles and entity handles are
//! rejected at compile time instead of being inferred as serializable.
//!
//! A type that needs a different representation declares `pub const reflection_adapter` with
//! `encode(allocator, value)` and `decode(value)`. The adapter owns that type's conversion and
//! invariants, and the type becomes a leaf: paths do not reach inside it and `validate` skips it.
//! The adapter may also declare `clone`, `destroy` and `remapEntities`, which `operationsOf` returns as the
//! `TypeOperations` callback table; a type without an adapter uses the structural defaults.
//!
//! Metadata is declared once next to the type and never duplicated:
//! ```zig
//! pub const reflection = .{
//!     .namespace = "game",
//!     .name = "Health",
//!     .version = 1,
//!     .fields = .{
//!         .current = .{ .min = 0, .max = 1000 },
//!         .maximum = .{ .min = 1, .read_only = true },
//!     },
//! };
//! ```
//! `namespace`, `name` and `version` identify the type for persistence. Per-field policies are
//! `min`, `max`, `read_only`, `transient`, `serialize`, `editable` and `script_visible`; unknown keys
//! and unknown field names are compile errors. `transient` and `serialize = false` fields must declare
//! a default, because persisted data restores them to it. `describeScript` returns the descriptor that
//! remote and script consumers may see, and hides every field without `script_visible = true`.
//! Presentation keys `label`, `units` and `range` only fill `FieldMetadata` for UI; they validate nothing.

const std = @import("std");
const core_reflection = @import("../reflection.zig");
const world_mod = @import("../world.zig");

const ReflectValue = core_reflection.ReflectValue;

/// Maximum nesting depth accepted by descriptors, value conversions and the binary codec.
pub const max_depth: u32 = 32;

/// Kinds of value types a `TypeDescriptor` can describe.
pub const TypeKind = enum {
    boolean,
    signed,
    unsigned,
    float,
    enumeration,
    structure,
    optional,
    array,
    tagged_union,
    /// Explicit adapter: a leaf whose representation is provided by `reflection_adapter`.
    custom,
};

/// The previous name of `TypeKind`, kept so existing code keeps compiling. New code uses `TypeKind`.
pub const Kind = TypeKind;

/// Policy declared for one struct field in the owning type's `reflection.fields` table.
pub const FieldPolicy = struct {
    /// Inclusive lower bound for numeric fields, enforced by `validate`.
    min: ?f64 = null,
    /// Inclusive upper bound for numeric fields, enforced by `validate`.
    max: ?f64 = null,
    /// When true, patches addressing this field (or anything inside it) are rejected.
    read_only: bool = false,
    /// When true, the field is runtime-only: it is left out of persistent encodings and remote or script
    /// patches cannot write it. Local patches still can. Persisted data restores the field's default.
    transient: bool = false,
    /// When false, the field stays in memory but is left out of persistent encodings: world snapshots,
    /// component encodings (prefab blobs included) and the value codec. Restored values use its default.
    serialize: bool = true,
    /// When false, patches that address this field (or anything inside it) are rejected with
    /// `NotEditable`, where `read_only` rejects with `ReadOnlyField`. Use it for fields that owning code
    /// sets and that patches must not change. Native code can still write them directly.
    editable: bool = true,
    /// Exposure to remote and script consumers. Default deny: without `true`, the field is absent from
    /// `describeScript`, and remote and script patches cannot address it (`PropertyNotFound`).
    script_visible: bool = false,
};

/// True when a field with `policy` is written to persistent encodings. A transient field is never
/// persisted, and a field with `serialize = false` is not persisted either.
pub fn isPersisted(policy: FieldPolicy) bool {
    return policy.serialize and !policy.transient;
}

/// Presentation metadata of one field, for tools and UI. Nothing here is validated, converted or enforced:
/// the values only describe how a field is shown. Invariants stay in `FieldPolicy`, so `range` never rejects
/// a value; use `min` and `max` for that. Declared in the field's `reflection.fields` entry with the keys
/// `label`, `units` and `range`, for example `.label = "Max health", .units = "hp", .range = .{ .min = 0, .max = 1000 }`.
pub const FieldMetadata = struct {
    /// Text that a UI shows instead of the field name.
    label: ?[]const u8 = null,
    /// Unit name shown next to the value, such as `m/s`. Values are never converted.
    units: ?[]const u8 = null,
    /// Display bounds for a slider or a bar. Not a validator.
    range: ?Range = null,
    /// Whether an editor should be offered. Taken from `FieldPolicy.editable`, which patches enforce, so the
    /// UI and the patch rules read one declaration.
    editable: bool = true,

    /// Display bounds of a field. Either side may be omitted.
    pub const Range = struct {
        /// Lower display bound.
        min: ?f64 = null,
        /// Upper display bound.
        max: ?f64 = null,
    };
};

/// One struct field of a described type.
pub const Field = struct {
    name: []const u8,
    type_desc: *const TypeDescriptor,
    /// True when the Zig field declares a default value.
    has_default: bool,
    policy: FieldPolicy,
    /// Presentation metadata for tools and UI. Not enforced; see `FieldMetadata`.
    metadata: FieldMetadata = .{},
};

/// One variant of a described tagged union.
pub const Variant = struct {
    name: []const u8,
    /// Null for payload-less (`void`) variants.
    type_desc: ?*const TypeDescriptor,
};

/// Recursive description of a native value type, generated at compile time.
pub const TypeDescriptor = struct {
    kind: TypeKind,
    /// Zig type name, for diagnostics only. It is never a persistent identity.
    type_name: []const u8,
    size: usize,
    /// Bit width of integers and floats; zero otherwise.
    bits: u16 = 0,
    /// Element count of an array; zero otherwise.
    len: usize = 0,
    /// Enum tag names in declaration order; empty otherwise.
    enum_names: []const []const u8 = &.{},
    /// Declared fields of a struct, in declaration order; empty otherwise.
    fields: []const Field = &.{},
    /// Variants of a tagged union, in declaration order; empty otherwise.
    variants: []const Variant = &.{},
    /// Child descriptor of an optional or of an array.
    child: ?*const TypeDescriptor = null,
    /// True for a `custom` leaf whose adapter declares `pub const managed = true`. Such a value owns runtime
    /// state (for example an asset lease) that its reflected form cannot rebuild, so raw patches reject it.
    managed: bool = false,
};

/// Errors that `toValue` can report.
pub const ToValueError = std.mem.Allocator.Error || error{DepthExceeded};

/// Errors that `fromValue` and `fromValueWith` can report.
pub const ConvertError = error{
    TypeMismatch,
    MissingField,
    UnknownField,
    UnknownVariant,
    OutOfRange,
    NonFiniteFloat,
    InvalidLength,
    DepthExceeded,
    /// An explicit adapter's `decode` rejected the value.
    AdapterRejected,
};

/// Options that control how strict `fromValueWith` is.
pub const ReadOptions = struct {
    /// `reject` fails on object keys that match no field; `ignore` skips them, which keeps
    /// readers forward compatible with values written by a newer schema.
    unknown_fields: enum { reject, ignore } = .reject,
};

/// Identity of a reflected type, taken from its `reflection` metadata.
pub const Identity = struct {
    namespace: []const u8,
    name: []const u8,
    version: u32,
    /// Version-independent identity derived from `namespace` and `name`.
    stable_id: core_reflection.StableTypeId,
};

/// Returns the static descriptor of `T`. The descriptor is built once per type and stays valid
/// for the lifetime of the program. It lists every field, including fields hidden from scripts.
pub fn describe(comptime T: type) *const TypeDescriptor {
    return describeView(T, .full);
}

/// Returns the descriptor of `T` as remote and script consumers may see it: fields without
/// `script_visible = true` are omitted at every depth. Built once per type, like `describe`.
pub fn describeScript(comptime T: type) *const TypeDescriptor {
    return describeView(T, .script);
}

/// Which fields a descriptor lists: every field, or only the ones visible to scripts.
const View = enum { full, script };

fn describeView(comptime T: type, comptime view: View) *const TypeDescriptor {
    return &Describer(T, view).descriptor;
}

fn Describer(comptime T: type, comptime view: View) type {
    return struct {
        const descriptor: TypeDescriptor = buildDescriptor(T, view);
    };
}

/// True when `T` declares `reflection_adapter`, an explicit conversion that replaces the structural
/// rules for `T`. The adapter owns the representation and invariants of its type, so the type is a
/// leaf: paths do not reach inside it and `validate` does not walk its fields.
fn hasAdapter(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => @hasDecl(T, "reflection_adapter"),
        else => false,
    };
}

/// Returns the `reflection_adapter` namespace of `T` after checking it provides `encode` and `decode`.
fn adapterOf(comptime T: type) type {
    const Adapter = T.reflection_adapter;
    if (!@hasDecl(Adapter, "encode") or !@hasDecl(Adapter, "decode")) {
        @compileError("reflection: " ++ @typeName(T) ++ ".reflection_adapter must declare encode and decode");
    }
    return Adapter;
}

/// True when the adapter of `T` declares `pub const managed = true`. Call only when `hasAdapter(T)` holds.
fn isManagedAdapter(comptime T: type) bool {
    const Adapter = T.reflection_adapter;
    return @hasDecl(Adapter, "managed") and Adapter.managed;
}

/// True when `T` reaches a managed adapter anywhere in its reflected structure. Raw patch and reset APIs refuse
/// such types, because their reflected form cannot rebuild the runtime state that the adapter stands for.
pub fn containsManaged(comptime T: type) bool {
    return descriptorHasManaged(describe(T));
}

fn descriptorHasManaged(desc: *const TypeDescriptor) bool {
    if (desc.managed) return true;
    for (desc.fields) |field| {
        if (descriptorHasManaged(field.type_desc)) return true;
    }
    for (desc.variants) |variant| {
        if (variant.type_desc) |child| {
            if (descriptorHasManaged(child)) return true;
        }
    }
    if (desc.child) |child| return descriptorHasManaged(child);
    return false;
}

fn buildDescriptor(comptime T: type, comptime view: View) TypeDescriptor {
    if (T == world_mod.EntityHandle) {
        @compileError("reflection: entity handles are not inferred as values; use an explicit entity reference adapter for " ++ @typeName(T));
    }
    if (comptime hasAdapter(T)) {
        _ = adapterOf(T);
        return .{ .kind = .custom, .type_name = @typeName(T), .size = @sizeOf(T), .managed = comptime isManagedAdapter(T) };
    }
    var desc = TypeDescriptor{ .kind = .boolean, .type_name = @typeName(T), .size = @sizeOf(T) };
    switch (@typeInfo(T)) {
        .bool => desc.kind = .boolean,
        .int => |int| {
            if (int.bits == 0 or int.bits > 64) @compileError("reflection: integer " ++ @typeName(T) ++ " must be 1..64 bits");
            desc.kind = if (int.signedness == .signed) .signed else .unsigned;
            desc.bits = int.bits;
        },
        .float => |float| {
            if (float.bits != 32 and float.bits != 64) @compileError("reflection: float " ++ @typeName(T) ++ " must be f32 or f64");
            desc.kind = .float;
            desc.bits = float.bits;
        },
        .@"enum" => |enum_info| {
            if (enum_info.mode == .nonexhaustive) @compileError("reflection: non-exhaustive enum " ++ @typeName(T) ++ " cannot be reflected");
            desc.kind = .enumeration;
            desc.enum_names = enumNamesOf(T);
        },
        .optional => |opt| {
            desc.kind = .optional;
            desc.child = describeView(opt.child, view);
        },
        .array => |arr| {
            if (arr.sentinel_ptr != null) @compileError("reflection: sentinel-terminated arrays are not supported: " ++ @typeName(T));
            desc.kind = .array;
            desc.len = arr.len;
            desc.child = describeView(arr.child, view);
        },
        .@"struct" => {
            desc.kind = .structure;
            desc.fields = fieldsOf(T, view);
        },
        .@"union" => {
            desc.kind = .tagged_union;
            desc.variants = variantsOf(T, view);
        },
        else => @compileError("reflection: " ++ @typeName(T) ++ " is not a serializable value type"),
    }
    return desc;
}

fn enumNamesOf(comptime T: type) []const []const u8 {
    const info = @typeInfo(T).@"enum";
    var names: [info.field_names.len][]const u8 = undefined;
    for (info.field_names, 0..) |name, i| names[i] = name;
    const final = names;
    return &final;
}

fn fieldsOf(comptime T: type, comptime view: View) []const Field {
    const info = @typeInfo(T).@"struct";
    if (info.is_tuple) @compileError("reflection: tuples are not supported: " ++ @typeName(T));
    validateMetadataKeys(T);
    const count = comptime visibleFieldCount(T, view);
    var out: [count]Field = undefined;
    var index: usize = 0;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldT, attrs| {
        const policy = comptime policyOf(T, name);
        comptime requireRestoreDefault(T, name, attrs.default_value_ptr != null);
        if (comptime view == .script and !policy.script_visible) continue;
        out[index] = .{
            .name = name,
            .type_desc = describeView(FieldT, view),
            .has_default = attrs.default_value_ptr != null,
            .policy = policy,
            .metadata = comptime metadataOf(T, name),
        };
        index += 1;
    }
    const final = out;
    return &final;
}

/// Number of fields that `view` lists for `T`.
fn visibleFieldCount(comptime T: type, comptime view: View) usize {
    var count: usize = 0;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (view == .full or policyOf(T, name).script_visible) count += 1;
    }
    return count;
}

/// Rejects a transient or non-persisted field without a default, because persisted data restores it to
/// that default. Checked for every field, so the rule holds whichever view is built first.
fn requireRestoreDefault(comptime T: type, comptime field_name: []const u8, comptime has_default: bool) void {
    if (!has_default and !isPersisted(policyOf(T, field_name))) {
        @compileError("reflection: " ++ @typeName(T) ++ "." ++ field_name ++ " is transient or not serialized and must declare a default");
    }
}

fn variantsOf(comptime T: type, comptime view: View) []const Variant {
    const info = @typeInfo(T).@"union";
    if (info.tag_type == null) @compileError("reflection: untagged union " ++ @typeName(T) ++ " cannot be reflected");
    var out: [info.field_names.len]Variant = undefined;
    inline for (info.field_names, info.field_types, 0..) |name, FieldT, i| {
        out[i] = .{
            .name = name,
            .type_desc = if (FieldT == void) null else describeView(FieldT, view),
        };
    }
    const final = out;
    return &final;
}

fn isOneOf(comptime key: []const u8, comptime allowed: []const []const u8) bool {
    inline for (allowed) |candidate| {
        if (std.mem.eql(u8, key, candidate)) return true;
    }
    return false;
}

fn validateMetadataKeys(comptime T: type) void {
    if (!@hasDecl(T, "reflection")) return;
    const meta = T.reflection;
    inline for (@typeInfo(@TypeOf(meta)).@"struct".field_names) |key| {
        if (!isOneOf(key, &.{ "namespace", "name", "version", "fields" })) {
            @compileError("reflection: unknown metadata key '" ++ key ++ "' on " ++ @typeName(T));
        }
    }
    if (@hasField(@TypeOf(meta), "fields")) {
        inline for (@typeInfo(@TypeOf(meta.fields)).@"struct".field_names) |field_name| {
            if (!@hasField(T, field_name)) {
                @compileError("reflection: fields metadata names unknown field '" ++ field_name ++ "' on " ++ @typeName(T));
            }
        }
    }
}

fn policyOf(comptime T: type, comptime field_name: []const u8) FieldPolicy {
    if (!@hasDecl(T, "reflection")) return .{};
    const meta = T.reflection;
    if (!@hasField(@TypeOf(meta), "fields")) return .{};
    if (!@hasField(@TypeOf(meta.fields), field_name)) return .{};
    const entry = @field(meta.fields, field_name);
    var policy: FieldPolicy = .{};
    inline for (@typeInfo(@TypeOf(entry)).@"struct".field_names) |key| {
        const value = @field(entry, key);
        if (comptime std.mem.eql(u8, key, "min")) {
            policy.min = @as(f64, value);
        } else if (comptime std.mem.eql(u8, key, "max")) {
            policy.max = @as(f64, value);
        } else if (comptime std.mem.eql(u8, key, "read_only")) {
            policy.read_only = value;
        } else if (comptime std.mem.eql(u8, key, "transient")) {
            policy.transient = value;
        } else if (comptime std.mem.eql(u8, key, "serialize")) {
            policy.serialize = value;
        } else if (comptime std.mem.eql(u8, key, "editable")) {
            policy.editable = value;
        } else if (comptime std.mem.eql(u8, key, "script_visible")) {
            policy.script_visible = value;
        } else if (comptime isMetadataKey(key)) {
            // Presentation keys are read by `metadataOf`; they never change behaviour.
        } else {
            @compileError("reflection: unknown field policy key '" ++ key ++ "' on " ++ @typeName(T) ++ "." ++ field_name);
        }
    }
    return policy;
}

/// True for the field-entry keys that describe presentation (`FieldMetadata`) rather than policy.
fn isMetadataKey(comptime key: []const u8) bool {
    return isOneOf(key, &.{ "label", "units", "range" });
}

/// Builds the presentation metadata of `T.field_name`. `editable` mirrors the policy declaration.
fn metadataOf(comptime T: type, comptime field_name: []const u8) FieldMetadata {
    var meta: FieldMetadata = .{ .editable = policyOf(T, field_name).editable };
    if (!@hasDecl(T, "reflection")) return meta;
    const declared = T.reflection;
    if (!@hasField(@TypeOf(declared), "fields")) return meta;
    if (!@hasField(@TypeOf(declared.fields), field_name)) return meta;
    const entry = @field(declared.fields, field_name);
    inline for (@typeInfo(@TypeOf(entry)).@"struct".field_names) |key| {
        const value = @field(entry, key);
        if (comptime std.mem.eql(u8, key, "label")) {
            meta.label = @as([]const u8, value);
        } else if (comptime std.mem.eql(u8, key, "units")) {
            meta.units = @as([]const u8, value);
        } else if (comptime std.mem.eql(u8, key, "range")) {
            meta.range = rangeOf(T, field_name, value);
        }
    }
    return meta;
}

/// Reads a `range = .{ .min = ..., .max = ... }` declaration, rejecting unknown sides and an inverted range.
fn rangeOf(comptime T: type, comptime field_name: []const u8, comptime value: anytype) FieldMetadata.Range {
    var range: FieldMetadata.Range = .{};
    inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |side| {
        if (comptime std.mem.eql(u8, side, "min")) {
            range.min = @as(f64, @field(value, side));
        } else if (comptime std.mem.eql(u8, side, "max")) {
            range.max = @as(f64, @field(value, side));
        } else {
            @compileError("reflection: range of " ++ @typeName(T) ++ "." ++ field_name ++ " accepts only min and max");
        }
    }
    if (range.min != null and range.max != null and range.min.? > range.max.?) {
        @compileError("reflection: range of " ++ @typeName(T) ++ "." ++ field_name ++ " has min above max");
    }
    return range;
}

/// True when the `mode` tree of `T` includes the field `name`.
fn keepsField(comptime T: type, comptime name: []const u8, comptime mode: ValueMode) bool {
    return mode == .live or isPersisted(policyOf(T, name));
}

/// Number of fields of struct `T` that the `mode` tree includes.
fn keptFieldCount(comptime T: type, comptime mode: ValueMode) usize {
    var count: usize = 0;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (keepsField(T, name, mode)) count += 1;
    }
    return count;
}

/// Reads the identity declared by `T.reflection` (`namespace`, `name` and `version`).
pub fn identityOf(comptime T: type) Identity {
    if (!@hasDecl(T, "reflection")) @compileError("reflection: " ++ @typeName(T) ++ " declares no `reflection` metadata");
    const meta = T.reflection;
    if (!@hasField(@TypeOf(meta), "namespace") or !@hasField(@TypeOf(meta), "name") or !@hasField(@TypeOf(meta), "version")) {
        @compileError("reflection: " ++ @typeName(T) ++ " requires .namespace, .name and .version in its reflection metadata");
    }
    const namespace: []const u8 = meta.namespace;
    const name: []const u8 = meta.name;
    return .{
        .namespace = namespace,
        .name = name,
        .version = @as(u32, meta.version),
        .stable_id = core_reflection.TypeRegistry.computeStableId(namespace, name),
    };
}

/// Converts `value` into an owned `ReflectValue`. Release the result with `deinit(allocator)`.
/// Every field is included, so patches can address transient and non-serialized fields.
pub fn toValue(comptime T: type, allocator: std.mem.Allocator, value: T) ToValueError!ReflectValue {
    return toValueAt(T, allocator, value, 0, .live);
}

/// Like `toValue`, but leaves out the fields that are not persisted (`isPersisted` is false). The value
/// codec uses this tree, so decoding restores those fields to their declared defaults. Release the
/// result with `deinit(allocator)`.
pub fn toPersistedValue(comptime T: type, allocator: std.mem.Allocator, value: T) ToValueError!ReflectValue {
    return toValueAt(T, allocator, value, 0, .persisted);
}

/// `live` keeps every field. `persisted` keeps only the fields that `isPersisted` accepts.
const ValueMode = enum { live, persisted };

fn toValueAt(comptime T: type, allocator: std.mem.Allocator, value: T, depth: u32, comptime mode: ValueMode) ToValueError!ReflectValue {
    if (depth > max_depth) return error.DepthExceeded;
    if (comptime hasAdapter(T)) return adapterOf(T).encode(allocator, value);
    switch (@typeInfo(T)) {
        .bool => return .{ .boolean = value },
        .int => |int| {
            if (int.signedness == .signed) return .{ .signed = @as(i64, value) };
            return .{ .unsigned = @as(u64, value) };
        },
        .float => return .{ .float = @as(f64, value) },
        .@"enum" => return .{ .string = try allocator.dupe(u8, @tagName(value)) },
        .optional => |opt| {
            const child = value orelse return .{ .optional = null };
            const ptr = try allocator.create(ReflectValue);
            errdefer allocator.destroy(ptr);
            ptr.* = try toValueAt(opt.child, allocator, child, depth + 1, mode);
            return .{ .optional = ptr };
        },
        .array => |arr| {
            const items = try allocator.alloc(ReflectValue, arr.len);
            var built: usize = 0;
            errdefer {
                for (items[0..built]) |*item| item.deinit(allocator);
                allocator.free(items);
            }
            for (value, 0..) |item, i| {
                items[i] = try toValueAt(arr.child, allocator, item, depth + 1, mode);
                built += 1;
            }
            return .{ .array = items };
        },
        .@"struct" => |info| {
            const fields = try allocator.alloc(ReflectValue.ObjectField, comptime keptFieldCount(T, mode));
            var built: usize = 0;
            errdefer {
                for (fields[0..built]) |*field| {
                    allocator.free(field.name);
                    field.value.deinit(allocator);
                }
                allocator.free(fields);
            }
            inline for (info.field_names, info.field_types) |name, FieldT| {
                if (comptime !keepsField(T, name, mode)) continue;
                const name_copy = try allocator.dupe(u8, name);
                errdefer allocator.free(name_copy);
                const field_value = try toValueAt(FieldT, allocator, @field(value, name), depth + 1, mode);
                fields[built] = .{ .name = name_copy, .value = field_value };
                built += 1;
            }
            return .{ .object = fields };
        },
        .@"union" => |info| {
            const active = std.meta.activeTag(value);
            inline for (info.field_names, info.field_types) |name, FieldT| {
                if (active == @field(std.meta.Tag(T), name)) {
                    const tag_copy = try allocator.dupe(u8, name);
                    errdefer allocator.free(tag_copy);
                    if (FieldT == void) {
                        return .{ .tagged = .{ .tag = tag_copy, .value = null } };
                    } else {
                        const ptr = try allocator.create(ReflectValue);
                        errdefer allocator.destroy(ptr);
                        ptr.* = try toValueAt(FieldT, allocator, @field(value, name), depth + 1, mode);
                        return .{ .tagged = .{ .tag = tag_copy, .value = ptr } };
                    }
                }
            }
            unreachable;
        },
        else => @compileError("reflection: unsupported type " ++ @typeName(T)),
    }
}

/// Builds a `T` from `value`, requiring every struct field that has no default. Missing fields
/// with a declared default take it, while explicit values (including zero and `null`) are kept.
pub fn fromValue(comptime T: type, value: *const ReflectValue) ConvertError!T {
    return fromValueWith(T, value, .{});
}

/// Like `fromValue`, with explicit `options` such as tolerating unknown keys.
pub fn fromValueWith(comptime T: type, value: *const ReflectValue, options: ReadOptions) ConvertError!T {
    return fromValueAt(T, value, options, 0);
}

fn fromValueAt(comptime T: type, value: *const ReflectValue, options: ReadOptions, depth: u32) ConvertError!T {
    if (depth > max_depth) return error.DepthExceeded;
    if (comptime hasAdapter(T)) return adapterOf(T).decode(value);
    switch (@typeInfo(T)) {
        .bool => return switch (value.*) {
            .boolean => |v| v,
            else => error.TypeMismatch,
        },
        .int => return switch (value.*) {
            .signed => |v| std.math.cast(T, v) orelse error.OutOfRange,
            .unsigned => |v| std.math.cast(T, v) orelse error.OutOfRange,
            else => error.TypeMismatch,
        },
        .float => return switch (value.*) {
            .float => |v| checkedFloat(T, v),
            .signed => |v| @as(T, @floatFromInt(v)),
            .unsigned => |v| @as(T, @floatFromInt(v)),
            else => error.TypeMismatch,
        },
        .@"enum" => return switch (value.*) {
            .string => |name| std.meta.stringToEnum(T, name) orelse error.UnknownVariant,
            else => error.TypeMismatch,
        },
        .optional => |opt| {
            switch (value.*) {
                .null => return null,
                .optional => |maybe| {
                    const child = maybe orelse return null;
                    return try fromValueAt(opt.child, child, options, depth + 1);
                },
                else => return error.TypeMismatch,
            }
        },
        .array => |arr| {
            const items = switch (value.*) {
                .array => |list| list,
                else => return error.TypeMismatch,
            };
            if (items.len != arr.len) return error.InvalidLength;
            var out: T = undefined;
            for (items, 0..) |*item, i| out[i] = try fromValueAt(arr.child, item, options, depth + 1);
            return out;
        },
        .@"struct" => |info| {
            const entries = switch (value.*) {
                .object => |list| list,
                else => return error.TypeMismatch,
            };
            if (options.unknown_fields == .reject) {
                for (entries) |entry| {
                    if (!isFieldName(T, entry.name)) return error.UnknownField;
                }
            }
            var out: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, FieldT, attrs| {
                if (findObjectField(entries, name)) |child| {
                    @field(out, name) = try fromValueAt(FieldT, child, options, depth + 1);
                } else if (attrs.defaultValue(FieldT)) |default_value| {
                    @field(out, name) = default_value;
                } else {
                    return error.MissingField;
                }
            }
            return out;
        },
        .@"union" => |info| {
            const tagged = switch (value.*) {
                .tagged => |t| t,
                else => return error.TypeMismatch,
            };
            inline for (info.field_names, info.field_types) |name, FieldT| {
                if (std.mem.eql(u8, tagged.tag, name)) {
                    if (FieldT == void) {
                        if (tagged.value != null) return error.TypeMismatch;
                        return @unionInit(T, name, {});
                    } else {
                        const payload = tagged.value orelse return error.TypeMismatch;
                        return @unionInit(T, name, try fromValueAt(FieldT, payload, options, depth + 1));
                    }
                }
            }
            return error.UnknownVariant;
        },
        else => @compileError("reflection: unsupported type " ++ @typeName(T)),
    }
}

fn checkedFloat(comptime T: type, v: f64) ConvertError!T {
    if (!std.math.isFinite(v)) return error.NonFiniteFloat;
    const out: T = @floatCast(v);
    if (!std.math.isFinite(out)) return error.OutOfRange;
    return out;
}

fn isFieldName(comptime T: type, name: []const u8) bool {
    inline for (@typeInfo(T).@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, name, field_name)) return true;
    }
    return false;
}

fn findObjectField(entries: []const ReflectValue.ObjectField, name: []const u8) ?*const ReflectValue {
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return &entry.value;
    }
    return null;
}

/// Errors reported by `validate` when a numeric value leaves its declared bounds.
pub const ValidateError = error{OutOfRange};

/// Checks every declared `min`/`max` bound of `value`, including bounds of nested values.
pub fn validate(comptime T: type, value: *const T) ValidateError!void {
    if (comptime hasAdapter(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, FieldT| {
            const policy = comptime policyOf(T, name);
            try validateField(FieldT, &@field(value.*, name), policy);
        },
        .optional => |opt| {
            if (value.*) |*child| try validate(opt.child, child);
        },
        .array => |arr| {
            for (value.*) |item| try validate(arr.child, &item);
        },
        .@"union" => |info| inline for (info.field_names, info.field_types) |name, FieldT| {
            if (FieldT != void) {
                if (std.meta.activeTag(value.*) == @field(std.meta.Tag(T), name)) {
                    try validate(FieldT, &@field(value.*, name));
                }
            }
        },
        else => {},
    }
}

fn validateField(comptime FieldT: type, ptr: *const FieldT, comptime policy: FieldPolicy) ValidateError!void {
    if (comptime (policy.min != null or policy.max != null)) {
        switch (@typeInfo(FieldT)) {
            .int => try checkRange(@as(f64, @floatFromInt(ptr.*)), policy),
            .float => try checkRange(@as(f64, @floatCast(ptr.*)), policy),
            else => @compileError("reflection: min/max bounds only apply to numeric fields, found " ++ @typeName(FieldT)),
        }
    }
    try validate(FieldT, ptr);
}

fn checkRange(v: f64, comptime policy: FieldPolicy) ValidateError!void {
    if (comptime policy.min) |lo| {
        if (v < lo) return error.OutOfRange;
    }
    if (comptime policy.max) |hi| {
        if (v > hi) return error.OutOfRange;
    }
}

/// Maps a native field type to its flat registry representation, or null when it has none.
fn flatFieldType(comptime FieldT: type) ?core_reflection.FieldType {
    return switch (FieldT) {
        bool => .bool_t,
        i32 => .i32_t,
        i64 => .i64_t,
        u32 => .u32_t,
        u64 => .u64_t,
        f32 => .f32_t,
        f64 => .f64_t,
        [2]f32 => .vec2_t,
        [3]f32 => .vec3_t,
        [4]f32 => .vec4_t,
        [64]u8 => .fixed_str64_t,
        else => if (@typeInfo(FieldT) == .@"enum" and @typeInfo(FieldT).@"enum".tag_type == u32) .enum_u32_t else null,
    };
}

fn flatDefault(comptime FieldT: type, comptime ft: core_reflection.FieldType, value: FieldT) core_reflection.FieldValue {
    return switch (ft) {
        .bool_t => .{ .bool_t = value },
        .i32_t => .{ .i32_t = value },
        .i64_t => .{ .i64_t = value },
        .u32_t => .{ .u32_t = value },
        .u64_t => .{ .u64_t = value },
        .f32_t => .{ .f32_t = value },
        .f64_t => .{ .f64_t = value },
        .vec2_t => .{ .vec2_t = value },
        .vec3_t => .{ .vec3_t = value },
        .vec4_t => .{ .vec4_t = value },
        .enum_u32_t => .{ .enum_u32_t = @backingInt(value) },
        .fixed_str64_t => .{ .fixed_str64_t = value },
        .entity_ref_t, .asset_ref_t => unreachable,
    };
}

/// Runtime copy of what the declaration says about one field.
fn flatInfo(comptime T: type, comptime name: []const u8, comptime FieldT: type) core_reflection.FieldInfo {
    const policy = policyOf(T, name);
    const metadata = metadataOf(T, name);
    return .{
        .label = metadata.label,
        .units = metadata.units,
        .range = metadata.range,
        .min = policy.min,
        .max = policy.max,
        .read_only = policy.read_only,
        .editable = policy.editable,
        .remote_visible = policy.script_visible,
        .enum_values = if (@typeInfo(FieldT) == .@"enum") enumValues(FieldT) else &.{},
    };
}

fn enumValues(comptime E: type) []const core_reflection.FieldInfo.EnumValue {
    const values = std.enums.values(E);
    var out: [values.len]core_reflection.FieldInfo.EnumValue = undefined;
    for (values, &out) |value, *entry| entry.* = .{ .name = @tagName(value), .value = @backingInt(value) };
    const final = out;
    return &final;
}

fn flatFields(comptime T: type) [@typeInfo(T).@"struct".field_names.len]core_reflection.FieldDescriptor {
    if (@typeInfo(T) != .@"struct") @compileError("reflection: flat schemas describe structs; " ++ @typeName(T) ++ " is not a struct");
    const info = @typeInfo(T).@"struct";
    if (info.is_tuple) @compileError("reflection: tuples are not supported: " ++ @typeName(T));
    var out: [info.field_names.len]core_reflection.FieldDescriptor = undefined;
    var cursor: usize = 0;
    var max_align: usize = 1;
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldT, attrs, i| {
        const ft = flatFieldType(FieldT) orelse @compileError("reflection: field '" ++ name ++ "' of " ++ @typeName(T) ++ " has no flat schema representation; use describe() and toValue() for it");
        const alignment = ft.alignment();
        max_align = @max(max_align, alignment);
        cursor = std.mem.alignForward(usize, cursor, alignment);
        if (@offsetOf(T, name) != cursor) {
            @compileError("reflection: " ++ @typeName(T) ++ " is not laid out sequentially at field '" ++ name ++ "'; declare it extern or order its fields by alignment");
        }
        comptime requireRestoreDefault(T, name, attrs.default_value_ptr != null);
        out[i] = .{
            .name = name,
            .field_type = ft,
            .offset = cursor,
            .default_value = if (attrs.defaultValue(FieldT)) |default_value| flatDefault(FieldT, ft, default_value) else null,
            .persisted = comptime isPersisted(policyOf(T, name)),
            .metadata = comptime flatInfo(T, name, FieldT),
        };
        cursor += ft.byteSize();
    }
    if (std.mem.alignForward(usize, cursor, max_align) != @sizeOf(T)) {
        @compileError("reflection: unexpected padding in " ++ @typeName(T) ++ "; declare it extern");
    }
    return out;
}

/// Registers `T` as a flat, blittable schema owned by `owner_id` (0 for core types) in `registry`.
///
/// Accepted fields are `bool`, `i32`, `i64`, `u32`, `u64`, `f32`, `f64`, `[2]f32`, `[3]f32`,
/// `[4]f32`, `[64]u8` and enums backed by `u32`. Other field types, and layouts that are not
/// sequential, are compile errors: such components can still be inspected through `describe`,
/// `toValue` and `fromValue`, which do not depend on the flat layout. The schema is idempotent for
/// identical declarations and conflicts with any other declaration under the same identity.
/// Fields that are transient or declare `serialize = false` are registered as not persisted, so
/// world snapshots and component encodings skip them and restore them to their default.
/// The schema's pool id is `World.comptimeTypeId(T)`, the pool that `World.registerComponent(T)` uses,
/// so snapshots and raw access reach the component registered through `App.registerReflectedComponent`.
pub fn registerFlatSchema(
    registry: *core_reflection.TypeRegistry,
    owner_id: u64,
    comptime T: type,
) !core_reflection.ComponentSchema {
    const identity = comptime identityOf(T);
    const fields = comptime flatFields(T);
    return registry.registerSchemaWithPool(
        owner_id,
        identity.namespace,
        identity.name,
        identity.version,
        .blittable,
        &fields,
        world_mod.World.comptimeTypeId(T),
    );
}

/// Errors of `TypeOperations.write`: the conversion and bounds errors of `fromValue` and `validate`, or
/// `ManagedWriteRequired` for a type with managed state, which a raw write cannot rebuild.
pub const WriteError = ConvertError || ValidateError || error{ManagedWriteRequired};

/// Errors of `TypeOperations.clone`: allocation failure, or `ManagedWriteRequired` for a managed type whose
/// adapter does not provide `clone`.
pub const CloneError = std.mem.Allocator.Error || error{ManagedWriteRequired};

/// Maps entity handles for a remap. Entity cloning and similar operations provide the mapping; the remap
/// callbacks of reflected types ask it for the new handle of every old handle they hold.
pub const EntityMapper = struct {
    /// Opaque state owned by the mapping's creator, passed to `map_fn`.
    context: *anyopaque,
    /// Returns the new handle of `old`, or null when `old` is not part of the mapping.
    map_fn: *const fn (context: *anyopaque, old: world_mod.EntityHandle) ?world_mod.EntityHandle,

    /// Returns the new handle of `old`, or null when `old` is not part of the mapping.
    pub fn map(self: EntityMapper, old: world_mod.EntityHandle) ?world_mod.EntityHandle {
        return self.map_fn(self.context, old);
    }
};

/// Callback table of one reflected type: the runtime form of its conversion, copy and remap rules, for
/// tools and for custom adapters. Every callback takes pointers to values of the type that `operationsOf`
/// was built for, passed as `*anyopaque`. Types that need nothing special use the structural defaults;
/// an adapter replaces `clone`, `destroy` and `remap_entities` by declaring `clone`, `destroy` and
/// `remapEntities` (see `operationsOf`).
pub const TypeOperations = struct {
    /// Encodes the value at `value` as an owned `ReflectValue`. The caller releases it.
    read: *const fn (allocator: std.mem.Allocator, value: *const anyopaque) ToValueError!ReflectValue,
    /// Decodes `tree`, validates the result and stores it at `value`. `value` is unchanged on error.
    write: *const fn (value: *anyopaque, tree: *const ReflectValue) WriteError!void,
    /// Stores an independent copy of the value at `source` in `destination`. `destination` must hold no
    /// owned resources, because the copy overwrites it without releasing them.
    clone: *const fn (allocator: std.mem.Allocator, source: *const anyopaque, destination: *anyopaque) CloneError!void,
    /// Releases the resources the value at `value` owns. A no-op for plain values.
    destroy: *const fn (allocator: std.mem.Allocator, value: *anyopaque) void,
    /// Rewrites the entity handles that the value at `value` holds, through `mapper`. Null for types that
    /// hold none, so the default path never calls a remap.
    remap_entities: ?*const fn (value: *anyopaque, mapper: EntityMapper) void,
};

/// True when `T` declares `reflection_adapter` with the optional operation `name`.
fn adapterDeclares(comptime T: type, comptime name: []const u8) bool {
    if (!hasAdapter(T)) return false;
    return @hasDecl(T.reflection_adapter, name);
}

/// True when the values of `T` hold entity handles that a remap must rewrite: an adapter declaring
/// `remapEntities`, or a structure, array, optional or tagged union with such a part.
fn hasRemap(comptime T: type) bool {
    if (adapterDeclares(T, "remapEntities")) return true;
    if (hasAdapter(T)) return false;
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_types) |FieldT| {
            if (hasRemap(FieldT)) return true;
        },
        .@"union" => |info| inline for (info.field_types) |FieldT| {
            if (FieldT != void and hasRemap(FieldT)) return true;
        },
        .array => |arr| return hasRemap(arr.child),
        .optional => |opt| return hasRemap(opt.child),
        else => {},
    }
    return false;
}

/// Rewrites the handles of `value` through `mapper`, visiting only the parts that hold a remapping adapter.
fn remapValue(comptime T: type, value: *T, mapper: EntityMapper) void {
    if (comptime adapterDeclares(T, "remapEntities")) {
        T.reflection_adapter.remapEntities(value, mapper);
        return;
    }
    if (comptime hasAdapter(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, FieldT| {
            if (comptime hasRemap(FieldT)) remapValue(FieldT, &@field(value.*, name), mapper);
        },
        .optional => |opt| {
            if (comptime hasRemap(opt.child)) {
                if (value.*) |*child| remapValue(opt.child, child, mapper);
            }
        },
        .array => |arr| {
            if (comptime hasRemap(arr.child)) {
                for (value) |*item| remapValue(arr.child, item, mapper);
            }
        },
        .@"union" => |info| inline for (info.field_names, info.field_types) |name, FieldT| {
            if (comptime FieldT != void and hasRemap(FieldT)) {
                if (std.meta.activeTag(value.*) == @field(std.meta.Tag(T), name)) remapValue(FieldT, &@field(value.*, name), mapper);
            }
        },
        else => {},
    }
}

/// Rewrites the entity handles held by `value` through `mapper`. Values without a remapping part are left
/// alone and never reach `mapper`.
pub fn remapEntities(comptime T: type, value: *T, mapper: EntityMapper) void {
    if (comptime !hasRemap(T)) return;
    remapValue(T, value, mapper);
}

/// Returns the callback table of `T`. Types without a `reflection_adapter` get the structural rules:
/// `read` and `write` use `toValue`, `fromValue` and `validate`, `clone` copies the value, `destroy` does
/// nothing and `remap_entities` is null when no part of the type holds an entity handle.
///
/// An adapter may refine the table with declarations that take the adapter's own value type:
/// `pub fn clone(value: *const T, allocator: std.mem.Allocator) std.mem.Allocator.Error!T` replaces the
/// bitwise copy, which is only valid for values that own no memory, `pub fn destroy(value: *T, allocator:
/// std.mem.Allocator) void` releases owned memory, and `pub fn remapEntities(value: *T, mapper: EntityMapper)
/// void` rewrites the entity handles the adapter stores. Without `clone`, a managed adapter refuses the copy
/// with `ManagedWriteRequired`. `write` always refuses managed types, as `patch.apply` does.
pub fn operationsOf(comptime T: type) TypeOperations {
    const Ops = struct {
        fn read(allocator: std.mem.Allocator, value: *const anyopaque) ToValueError!ReflectValue {
            const typed: *const T = @ptrCast(@alignCast(value));
            return toValue(T, allocator, typed.*);
        }

        fn write(value: *anyopaque, tree: *const ReflectValue) WriteError!void {
            if (comptime containsManaged(T)) return error.ManagedWriteRequired;
            const typed: *T = @ptrCast(@alignCast(value));
            const next = try fromValue(T, tree);
            try validate(T, &next);
            typed.* = next;
        }

        fn clone(allocator: std.mem.Allocator, source: *const anyopaque, destination: *anyopaque) CloneError!void {
            const from: *const T = @ptrCast(@alignCast(source));
            const to: *T = @ptrCast(@alignCast(destination));
            if (comptime adapterDeclares(T, "clone")) {
                to.* = try T.reflection_adapter.clone(from, allocator);
            } else {
                if (comptime containsManaged(T)) return error.ManagedWriteRequired;
                to.* = from.*;
            }
        }

        fn destroy(allocator: std.mem.Allocator, value: *anyopaque) void {
            if (comptime adapterDeclares(T, "destroy")) {
                const typed: *T = @ptrCast(@alignCast(value));
                T.reflection_adapter.destroy(typed, allocator);
            }
        }

        fn remap(value: *anyopaque, mapper: EntityMapper) void {
            const typed: *T = @ptrCast(@alignCast(value));
            remapValue(T, typed, mapper);
        }
    };
    return .{
        .read = &Ops.read,
        .write = &Ops.write,
        .clone = &Ops.clone,
        .destroy = &Ops.destroy,
        .remap_entities = if (comptime hasRemap(T)) &Ops.remap else null,
    };
}

test "describe exposes nested struct, array and optional structure" {
    const Inner = struct { amount: u32 = 1 };
    const Outer = struct { items: [2]Inner, maybe: ?Inner = null, label: bool = true };
    const desc = describe(Outer);
    try std.testing.expectEqual(Kind.structure, desc.kind);
    try std.testing.expectEqual(@as(usize, 3), desc.fields.len);
    try std.testing.expectEqual(Kind.array, desc.fields[0].type_desc.kind);
    try std.testing.expectEqual(@as(usize, 2), desc.fields[0].type_desc.len);
    try std.testing.expectEqual(Kind.structure, desc.fields[0].type_desc.child.?.kind);
    try std.testing.expectEqual(Kind.optional, desc.fields[1].type_desc.kind);
    try std.testing.expect(desc.fields[2].has_default);
}
