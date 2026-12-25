//! Runtime Reflection & Component Schema Registry (`core/reflection`).
//!
//! Enables dynamic component registration, inspection, and serialization across
//! Zig, C ABI plugins, and scripting runtimes without recompiling the host.
//!
//! Features:
//! - Deterministic `SchemaId` computed from `namespace + name + version`.
//! - Automatic C-like field alignment and offset calculation (`FieldDescriptor`).
//! - Three storage policies: `blittable`, `managed_handle`, and `blob`.
//! - Safe dynamic `getField()` / `setField()` over raw component byte slices.
//!
//! Native Zig types are reflected through the comptime submodules: `native` derives recursive
//! descriptors and converts values to `ReflectValue`, `patch` applies validated transactional
//! updates, and `codec` stores versioned, checksummed envelopes.

const std = @import("std");
const world_mod = @import("world.zig");
const path_mod = @import("reflection/path.zig");

/// Comptime reflection of native Zig value types: descriptors, conversions and bounds validation.
pub const native = @import("reflection/native.zig");
/// Transactional, validated patches over native reflected values.
pub const patch = @import("reflection/patch.zig");
/// Versioned binary codec with identity, schema version, checksum and limits.
pub const codec = @import("reflection/codec.zig");
/// Canonical property paths (`inventory.items[0].amount`) with escaping and length and depth limits.
pub const path = @import("reflection/path.zig");
/// JSON form of reflected values, for tools and network protocols.
pub const json = @import("reflection/json.zig");

pub const FieldType = enum {
    bool_t,
    i32_t,
    i64_t,
    u32_t,
    u64_t,
    f32_t,
    f64_t,
    vec2_t,
    vec3_t,
    vec4_t,
    enum_u32_t,
    entity_ref_t,
    asset_ref_t,
    fixed_str64_t,

    pub fn byteSize(self: FieldType) usize {
        return switch (self) {
            .bool_t => 1,
            .i32_t, .u32_t, .f32_t, .enum_u32_t => 4,
            .i64_t, .u64_t, .f64_t, .vec2_t, .entity_ref_t, .asset_ref_t => 8,
            .vec3_t => 12,
            .vec4_t => 16,
            .fixed_str64_t => 64,
        };
    }

    pub fn alignment(self: FieldType) usize {
        return switch (self) {
            .bool_t, .fixed_str64_t => 1,
            .i32_t, .u32_t, .f32_t, .vec2_t, .vec3_t, .vec4_t, .enum_u32_t, .entity_ref_t => 4,
            .i64_t, .u64_t, .f64_t, .asset_ref_t => 8,
        };
    }
};

pub const FieldValue = union(FieldType) {
    bool_t: bool,
    i32_t: i32,
    i64_t: i64,
    u32_t: u32,
    u64_t: u64,
    f32_t: f32,
    f64_t: f64,
    vec2_t: [2]f32,
    vec3_t: [3]f32,
    vec4_t: [4]f32,
    enum_u32_t: u32,
    entity_ref_t: world_mod.EntityHandle,
    asset_ref_t: u64,
    fixed_str64_t: [64]u8,
};

pub const StoragePolicy = enum {
    blittable,
    managed_handle,
    blob,
};

/// One field of a component schema.
pub const FieldDescriptor = struct {
    name: []const u8,
    field_type: FieldType,
    offset: usize = 0,
    default_value: ?FieldValue = null,
    /// False when world snapshots and component encodings leave the field out. Such a field stays in
    /// memory, and decoded components restore it to `default_value`. Native transient and
    /// `serialize = false` fields are registered this way.
    persisted: bool = true,
    /// Presentation and edit rules, for tools. It is not part of the layout: registering the same fields with other
    /// metadata returns the existing schema unchanged.
    metadata: FieldInfo = .{},
};

/// Runtime form of a field's `native.FieldMetadata` and `native.FieldPolicy`. Schemas registered through the C ABI or
/// scripting may leave it at its defaults. The registry copies the strings.
pub const FieldInfo = struct {
    /// Text that a UI shows instead of the field name.
    label: ?[]const u8 = null,
    /// Unit shown next to the value, such as `m/s`.
    units: ?[]const u8 = null,
    /// Display bounds. They never reject a value.
    range: ?native.FieldMetadata.Range = null,
    /// Inclusive bounds that `TypeRegistry.setFieldChecked` enforces.
    min: ?f64 = null,
    max: ?f64 = null,
    /// `setFieldChecked` refuses fields that are read-only or not editable.
    read_only: bool = false,
    editable: bool = true,
    /// False when the declaration does not mark the field `script_visible`. Remote tools must not show or change such
    /// a field. Schemas without a native declaration have no visibility rules, so their fields stay visible.
    remote_visible: bool = true,
    /// Names of an `enum_u32_t` field's values. Empty when they are unknown.
    enum_values: []const EnumValue = &.{},

    pub const EnumValue = struct { name: []const u8, value: u32 };

    fn clone(self: FieldInfo, allocator: std.mem.Allocator) !FieldInfo {
        var copy = self;
        copy.label = if (self.label) |text| try allocator.dupe(u8, text) else null;
        errdefer if (copy.label) |text| allocator.free(text);
        copy.units = if (self.units) |text| try allocator.dupe(u8, text) else null;
        errdefer if (copy.units) |text| allocator.free(text);
        const values = try allocator.alloc(EnumValue, self.enum_values.len);
        var built: usize = 0;
        errdefer {
            for (values[0..built]) |entry| allocator.free(entry.name);
            allocator.free(values);
        }
        for (self.enum_values) |entry| {
            values[built] = .{ .name = try allocator.dupe(u8, entry.name), .value = entry.value };
            built += 1;
        }
        copy.enum_values = values;
        return copy;
    }

    fn deinit(self: FieldInfo, allocator: std.mem.Allocator) void {
        if (self.label) |text| allocator.free(text);
        if (self.units) |text| allocator.free(text);
        for (self.enum_values) |entry| allocator.free(entry.name);
        allocator.free(self.enum_values);
    }
};

pub const SchemaId = u64;

/// Version-independent 128-bit identity of a component type (`namespace.name`). Persisted data
/// stores this plus a schema version, never a runtime index or a Zig type name hash.
pub const StableTypeId = u128;

/// Stable reference to one version of a reflected type: the version-independent `id` (see `StableTypeId`)
/// and the schema `version`. Unlike a `ComponentTypeId` or a `SchemaId`, which are runtime values, it stays
/// valid across builds and resolves through `TypeRegistry.getVersion`.
pub const TypeRef = struct {
    /// Version-independent identity of the type.
    id: StableTypeId,
    /// Schema version of the referenced layout.
    version: u32,

    /// Returns the reference of the type that `T.reflection` declares.
    pub fn of(comptime T: type) TypeRef {
        const identity = native.identityOf(T);
        return .{ .id = identity.stable_id, .version = identity.version };
    }

    /// True when both references name the same type and version.
    pub fn eql(a: TypeRef, b: TypeRef) bool {
        return a.id == b.id and a.version == b.version;
    }

    /// Returns the schema that this reference names in `registry`, or null when that version is not registered.
    pub fn resolve(self: TypeRef, registry: *const TypeRegistry) ?ComponentSchema {
        return registry.getVersion(self.id, self.version);
    }
};

/// Owned dynamic value used by tools, migrations, and serializers that need nested reflected data.
/// Arrays and objects are allocator-owned; object keys and strings are copied by `clone`.
pub const ReflectValue = union(enum) {
    null,
    boolean: bool,
    signed: i64,
    unsigned: u64,
    float: f64,
    string: []u8,
    array: []ReflectValue,
    object: []ObjectField,
    optional: ?*ReflectValue,
    tagged: TaggedValue,

    pub const ObjectField = struct { name: []u8, value: ReflectValue };
    pub const TaggedValue = struct { tag: []u8, value: ?*ReflectValue };
    pub const Difference = struct {
        allocator: std.mem.Allocator,
        paths: [][]u8,
        pub fn deinit(self: *Difference) void {
            for (self.paths) |entry_path| self.allocator.free(entry_path);
            self.allocator.free(self.paths);
        }
    };

    pub fn deinit(self: *ReflectValue, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .string => |value| allocator.free(value),
            .array => |values| {
                for (values) |*value| value.deinit(allocator);
                allocator.free(values);
            },
            .object => |fields| {
                for (fields) |*field| {
                    allocator.free(field.name);
                    field.value.deinit(allocator);
                }
                allocator.free(fields);
            },
            .optional => |maybe| if (maybe) |value| {
                value.deinit(allocator);
                allocator.destroy(value);
            },
            .tagged => |tagged| {
                allocator.free(tagged.tag);
                if (tagged.value) |value| {
                    value.deinit(allocator);
                    allocator.destroy(value);
                }
            },
            else => {},
        }
        self.* = .null;
    }

    pub fn clone(self: *const ReflectValue, allocator: std.mem.Allocator) anyerror!ReflectValue {
        return switch (self.*) {
            .null => .null,
            .boolean => |v| .{ .boolean = v },
            .signed => |v| .{ .signed = v },
            .unsigned => |v| .{ .unsigned = v },
            .float => |v| .{ .float = v },
            .string => |v| .{ .string = try allocator.dupe(u8, v) },
            .array => |items| blk: {
                const out = try allocator.alloc(ReflectValue, items.len);
                var done: usize = 0;
                errdefer {
                    for (out[0..done]) |*item| item.deinit(allocator);
                    allocator.free(out);
                }
                for (items, 0..) |*item, i| {
                    out[i] = try item.clone(allocator);
                    done += 1;
                }
                break :blk .{ .array = out };
            },
            .object => |fields| blk: {
                const out = try allocator.alloc(ObjectField, fields.len);
                var done: usize = 0;
                errdefer {
                    for (out[0..done]) |*field| {
                        allocator.free(field.name);
                        field.value.deinit(allocator);
                    }
                    allocator.free(out);
                }
                for (fields, 0..) |field, i| {
                    const name = try allocator.dupe(u8, field.name);
                    const value = field.value.clone(allocator) catch |err| {
                        allocator.free(name);
                        return err;
                    };
                    out[i] = .{ .name = name, .value = value };
                    done += 1;
                }
                break :blk .{ .object = out };
            },
            .optional => |maybe| blk: {
                if (maybe) |v| {
                    const ptr = try allocator.create(ReflectValue);
                    errdefer allocator.destroy(ptr);
                    ptr.* = try v.clone(allocator);
                    break :blk .{ .optional = ptr };
                }
                break :blk .{ .optional = null };
            },
            .tagged => |tagged| blk: {
                const name = try allocator.dupe(u8, tagged.tag);
                errdefer allocator.free(name);
                if (tagged.value) |v| {
                    const ptr = try allocator.create(ReflectValue);
                    errdefer allocator.destroy(ptr);
                    ptr.* = try v.clone(allocator);
                    break :blk .{ .tagged = .{ .tag = name, .value = ptr } };
                }
                break :blk .{ .tagged = .{ .tag = name, .value = null } };
            },
        };
    }

    pub fn eql(a: *const ReflectValue, b: *const ReflectValue) bool {
        if (@as(std.meta.Tag(ReflectValue), a.*) != @as(std.meta.Tag(ReflectValue), b.*)) return false;
        return switch (a.*) {
            .null => true,
            .boolean => |v| v == b.boolean,
            .signed => |v| v == b.signed,
            .unsigned => |v| v == b.unsigned,
            .float => |v| v == b.float,
            .string => |v| std.mem.eql(u8, v, b.string),
            .array => |items| items.len == b.array.len and blk: {
                for (items, b.array) |*x, *y| if (!eql(x, y)) break :blk false;
                break :blk true;
            },
            .object => |fields| fields.len == b.object.len and blk: {
                for (fields, b.object) |x, y| if (!std.mem.eql(u8, x.name, y.name) or !eql(&x.value, &y.value)) break :blk false;
                break :blk true;
            },
            .optional => |maybe| if (maybe) |v| if (b.optional) |other| eql(v, other) else false else b.optional == null,
            .tagged => |v| std.mem.eql(u8, v.tag, b.tagged.tag) and (if (v.value) |x| if (b.tagged.value) |y| eql(x, y) else false else b.tagged.value == null),
        };
    }

    /// Resolves a canonical path such as `stats.weapons.0.damage` or `stats.weapons[0].damage` (see
    /// `reflection/path.zig` for escaping). Returns null when the path is malformed or does not resolve.
    pub fn getPath(self: *const ReflectValue, text: []const u8) ?*const ReflectValue {
        const parsed = path_mod.parse(text) catch return null;
        var current = self;
        for (0..parsed.len()) |index| {
            const part = parsed.segment(index);
            // Optionals are transparent: a present value is addressed by the next segment, not its own name.
            while (std.meta.activeTag(current.*) == .optional) current = current.optional orelse return null;
            switch (current.*) {
                .object => |fields| {
                    var found: ?*const ReflectValue = null;
                    for (fields) |*field| if (std.mem.eql(u8, field.name, part)) {
                        found = &field.value;
                        break;
                    };
                    current = found orelse return null;
                },
                .array => |items| {
                    const item_index = std.fmt.parseInt(usize, part, 10) catch return null;
                    if (item_index >= items.len) return null;
                    current = &items[item_index];
                },
                .tagged => |tagged| {
                    if (!std.mem.eql(u8, tagged.tag, part)) return null;
                    current = tagged.value orelse return null;
                },
                else => return null,
            }
        }
        return current;
    }

    /// Replaces an existing reflected property, addressed by a canonical path, with an owned clone of `value`.
    /// Fails with the path errors of `reflection/path.zig` for malformed text, and with `PropertyNotFound`
    /// when the path does not resolve. The tree is unchanged on error.
    pub fn setPath(self: *ReflectValue, allocator: std.mem.Allocator, text: []const u8, value: *const ReflectValue) !void {
        const parsed = try path_mod.parse(text);
        try setPathParts(self, allocator, &parsed, 0, value);
    }

    fn setPathParts(self: *ReflectValue, allocator: std.mem.Allocator, parsed: *const path_mod.Path, depth: usize, value: *const ReflectValue) !void {
        // Optionals are transparent, as in `getPath`: the present value consumes the same segment.
        // Treating the optional as a segment would replace the whole inner value.
        if (std.meta.activeTag(self.*) == .optional) {
            const inner = self.optional orelse return error.PropertyNotFound;
            return setPathParts(inner, allocator, parsed, depth, value);
        }
        const part = parsed.segment(depth);
        const is_last = depth + 1 == parsed.len();
        var target: *ReflectValue = undefined;
        switch (self.*) {
            .object => |fields| {
                var found: ?*ReflectValue = null;
                for (fields) |*field| if (std.mem.eql(u8, field.name, part)) {
                    found = &field.value;
                    break;
                };
                target = found orelse return error.PropertyNotFound;
            },
            .array => |items| {
                const index = std.fmt.parseInt(usize, part, 10) catch return error.InvalidArrayIndex;
                if (index >= items.len) return error.PropertyNotFound;
                target = &items[index];
            },
            .tagged => |tagged| {
                if (!std.mem.eql(u8, tagged.tag, part)) return error.PropertyNotFound;
                target = tagged.value orelse return error.PropertyNotFound;
            },
            else => return error.PropertyNotFound,
        }
        if (is_last) {
            const replacement = try value.clone(allocator);
            target.deinit(allocator);
            target.* = replacement;
        } else try setPathParts(target, allocator, parsed, depth + 1, value);
    }

    /// Deeply compares values and returns changed property paths. Object key sets are compared by name.
    pub fn diff(allocator: std.mem.Allocator, a: *const ReflectValue, b: *const ReflectValue) !Difference {
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |entry_path| allocator.free(entry_path);
            paths.deinit(allocator);
        }
        try diffInto(allocator, a, b, "", &paths);
        return .{ .allocator = allocator, .paths = try paths.toOwnedSlice(allocator) };
    }

    fn diffInto(allocator: std.mem.Allocator, a: *const ReflectValue, b: *const ReflectValue, prefix: []const u8, out: *std.ArrayList([]u8)) !void {
        if (eql(a, b)) return;
        if (a.* == .object and b.* == .object) {
            for (a.object) |field| {
                const child = b.getField(field.name) orelse {
                    const entry_path = try joinPath(allocator, prefix, field.name);
                    defer allocator.free(entry_path);
                    try out.append(allocator, try allocator.dupe(u8, entry_path));
                    continue;
                };
                const entry_path = try joinPath(allocator, prefix, field.name);
                defer allocator.free(entry_path);
                try diffInto(allocator, &field.value, child, entry_path, out);
            }
            for (b.object) |field| if (a.getField(field.name) == null) {
                const entry_path = try joinPath(allocator, prefix, field.name);
                defer allocator.free(entry_path);
                try out.append(allocator, try allocator.dupe(u8, entry_path));
            };
            return;
        }
        if (a.* == .array and b.* == .array) {
            const common = @min(a.array.len, b.array.len);
            for (a.array[0..common], b.array[0..common], 0..) |*left, *right, index| {
                const part = try std.fmt.allocPrint(allocator, "{d}", .{index});
                defer allocator.free(part);
                const entry_path = try joinPath(allocator, prefix, part);
                defer allocator.free(entry_path);
                try diffInto(allocator, left, right, entry_path, out);
            }
            var index = common;
            while (index < a.array.len) : (index += 1) {
                const part = try std.fmt.allocPrint(allocator, "{d}", .{index});
                defer allocator.free(part);
                const entry_path = try joinPath(allocator, prefix, part);
                defer allocator.free(entry_path);
                try out.append(allocator, try allocator.dupe(u8, entry_path));
            }
            while (index < b.array.len) : (index += 1) {
                const part = try std.fmt.allocPrint(allocator, "{d}", .{index});
                defer allocator.free(part);
                const entry_path = try joinPath(allocator, prefix, part);
                defer allocator.free(entry_path);
                try out.append(allocator, try allocator.dupe(u8, entry_path));
            }
            return;
        }
        try out.append(allocator, try allocator.dupe(u8, if (prefix.len == 0) "$" else prefix));
    }

    fn getField(self: *const ReflectValue, name: []const u8) ?*const ReflectValue {
        if (self.* != .object) return null;
        for (self.object) |*field| if (std.mem.eql(u8, field.name, name)) return &field.value;
        return null;
    }
    /// Joins a canonical path `prefix` and one segment. The segment is escaped, so names with separators
    /// round-trip through `getPath` and `setPath`.
    fn joinPath(allocator: std.mem.Allocator, prefix: []const u8, part: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (prefix.len > 0) {
            try out.appendSlice(allocator, prefix);
            try out.append(allocator, '.');
        }
        try path_mod.appendEscaped(allocator, &out, part);
        return out.toOwnedSlice(allocator);
    }
};

test "dynamic reflected values clone, resolve paths, and report nested differences" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const object_fields = try alloc.alloc(ReflectValue.ObjectField, 1);
    object_fields[0] = .{ .name = try alloc.dupe(u8, "stats"), .value = .{ .object = try alloc.alloc(ReflectValue.ObjectField, 1) } };
    object_fields[0].value.object[0] = .{ .name = try alloc.dupe(u8, "health"), .value = .{ .signed = 100 } };
    var left = ReflectValue{ .object = object_fields };
    defer left.deinit(alloc);
    var right = try left.clone(alloc);
    defer right.deinit(alloc);
    right.object[0].value.object[0].value.signed = 75;
    try testing.expectEqual(@as(i64, 75), right.getPath("stats.health").?.signed);
    const replacement = ReflectValue{ .signed = 60 };
    try right.setPath(alloc, "stats.health", &replacement);
    try testing.expectEqual(@as(i64, 60), right.getPath("stats.health").?.signed);
    var changes = try ReflectValue.diff(alloc, &left, &right);
    defer changes.deinit();
    try testing.expectEqual(@as(usize, 1), changes.paths.len);
    try testing.expectEqualStrings("stats.health", changes.paths[0]);
}

test "filtered world snapshots select entities and reflected component types" {
    const testing = std.testing;
    var registry = TypeRegistry.init(testing.allocator);
    defer registry.deinit();
    const schema = try registry.registerSchema("game", "Health", 1, .blittable, &.{.{ .name = "value", .field_type = .i32_t }});
    var world = world_mod.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const type_id = try world.registerComponentDesc(.{ .name = "game.Health", .size = schema.byte_size, .alignment = 4, .schema_version = 1 });
    const first = try world.spawn();
    const second = try world.spawn();
    var bytes: [4]u8 = undefined;
    try TypeRegistry.setField(schema, &bytes, "value", .{ .i32_t = 10 });
    try world.setRaw(first, type_id, &bytes);
    try TypeRegistry.setField(schema, &bytes, "value", .{ .i32_t = 20 });
    try world.setRaw(second, type_id, &bytes);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);
    try registry.serializeWorldFiltered(testing.allocator, &world, &output, .{ .entities = &.{second}, .included_types = &.{schema.stable_id} });
    try testing.expectEqualStrings("ZENGYWLD", output.items[0..8]);
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, output.items[8..12], .little));
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, output.items[12..16], .little));
    try testing.expectEqual(world.guidHighWatermark(), std.mem.readInt(u128, output.items[16..32], .little));
    try testing.expectEqual(second.index, std.mem.readInt(u32, output.items[32..36], .little));
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, output.items[40..44], .little));
}

/// Upgrades the raw bytes of version `v` into the layout of version `v + 1`.
/// The returned buffer is owned by `allocator` (the registry frees it after use).
pub const MigrationFn = *const fn (allocator: std.mem.Allocator, old_bytes: []const u8) anyerror![]u8;

pub const ComponentSchema = struct {
    schema_id: SchemaId,
    stable_id: StableTypeId,
    component_type_id: world_mod.ComponentTypeId,
    owner_id: u64 = 0,
    namespace: []const u8,
    name: []const u8,
    version: u32,
    storage: StoragePolicy,
    byte_size: usize,
    fields: []FieldDescriptor,
};

pub const TypeRegistry = struct {
    allocator: std.mem.Allocator,
    schemas: std.AutoHashMapUnmanaged(SchemaId, ComponentSchema),
    name_to_schema: std.StringHashMapUnmanaged(SchemaId),
    /// Latest registered version per stable type id.
    latest_version: std.AutoHashMapUnmanaged(StableTypeId, u32) = .empty,
    /// `(stable id, from version)` -> owner and migration producing `from version + 1`.
    migrations: std.AutoHashMapUnmanaged(MigrationKey, MigrationRecord) = .empty,
    /// Stable id -> `(namespace, name)` strings borrowed from the schema entries, so decoding can
    /// find any registered version of a type.
    stable_names: std.AutoHashMapUnmanaged(StableTypeId, SchemaId) = .empty,

    const MigrationKey = struct { stable_id: StableTypeId, from_version: u32 };
    const MigrationRecord = struct { owner_id: u64, func: MigrationFn };

    pub fn init(allocator: std.mem.Allocator) TypeRegistry {
        return .{
            .allocator = allocator,
            .schemas = .empty,
            .name_to_schema = .empty,
        };
    }

    pub fn deinit(self: *TypeRegistry) void {
        var it = self.schemas.valueIterator();
        while (it.next()) |schema| {
            self.allocator.free(schema.namespace);
            self.allocator.free(schema.name);
            for (schema.fields) |f| {
                f.metadata.deinit(self.allocator);
                self.allocator.free(f.name);
            }
            self.allocator.free(schema.fields);
        }
        self.schemas.deinit(self.allocator);
        self.latest_version.deinit(self.allocator);
        self.migrations.deinit(self.allocator);
        self.stable_names.deinit(self.allocator);

        var name_it = self.name_to_schema.keyIterator();
        while (name_it.next()) |k| {
            self.allocator.free(k.*);
        }
        self.name_to_schema.deinit(self.allocator);
    }

    /// Computes the version-independent stable id of `namespace.name` (two independent 64-bit
    /// hashes concatenated, making accidental collisions negligible).
    pub fn computeStableId(namespace: []const u8, name: []const u8) StableTypeId {
        var lo = std.hash.Wyhash.init(0x243f6a8885a308d3);
        var hi = std.hash.Wyhash.init(0x13198a2e03707344);
        inline for (.{ &lo, &hi }) |h| {
            h.update(namespace);
            h.update(".");
            h.update(name);
        }
        return (@as(u128, hi.final()) << 64) | lo.final();
    }

    pub fn computeSchemaId(namespace: []const u8, name: []const u8, version: u32) SchemaId {
        var hasher = std.hash.Wyhash.init(0x517cc1b727220a95);
        hasher.update(namespace);
        hasher.update(".");
        hasher.update(name);
        hasher.update(":");
        hasher.update(std.mem.asBytes(&version));
        return hasher.final();
    }

    pub fn registerSchema(
        self: *TypeRegistry,
        namespace: []const u8,
        name: []const u8,
        version: u32,
        storage: StoragePolicy,
        input_fields: []const FieldDescriptor,
    ) !ComponentSchema {
        return self.registerSchemaWithOwner(0, namespace, name, version, storage, input_fields);
    }

    /// Registers a component schema associated with `owner_id` (0 for built-in/core types). Its pool id is
    /// derived from `namespace.name`, the identity that dynamic components use in `World`.
    pub fn registerSchemaWithOwner(
        self: *TypeRegistry,
        owner_id: u64,
        namespace: []const u8,
        name: []const u8,
        version: u32,
        storage: StoragePolicy,
        input_fields: []const FieldDescriptor,
    ) !ComponentSchema {
        return self.registerSchemaWithPool(owner_id, namespace, name, version, storage, input_fields, null);
    }

    /// Like `registerSchemaWithOwner`, but the schema's `component_type_id` (the `World` pool that snapshots
    /// and raw access use) is `component_type_id` when given. Native reflected types pass
    /// `World.comptimeTypeId(T)`, the key of the pool that `World.registerComponent(T)` creates, so the schema
    /// and the pool name the same component. Null derives the id from `namespace.name`.
    /// A schema with the same identity but another pool id is a conflict.
    pub fn registerSchemaWithPool(
        self: *TypeRegistry,
        owner_id: u64,
        namespace: []const u8,
        name: []const u8,
        version: u32,
        storage: StoragePolicy,
        input_fields: []const FieldDescriptor,
        component_type_id: ?world_mod.ComponentTypeId,
    ) !ComponentSchema {
        const schema_id = computeSchemaId(namespace, name, version);
        const pool_id = component_type_id orelse try dynamicNameTypeId(self.allocator, namespace, name);
        if (self.schemas.get(schema_id)) |existing| {
            if (!schemaMatches(existing, owner_id, namespace, name, version, storage, pool_id, input_fields)) return error.SchemaConflict;
            return existing;
        }

        const ns_copy = try self.allocator.dupe(u8, namespace);
        errdefer self.allocator.free(ns_copy);
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);

        const fields = try self.allocator.alloc(FieldDescriptor, input_fields.len);
        errdefer self.allocator.free(fields);

        var initialized_fields: usize = 0;
        errdefer {
            for (fields[0..initialized_fields]) |f| {
                f.metadata.deinit(self.allocator);
                self.allocator.free(f.name);
            }
        }

        var cursor: usize = 0;
        var max_align: usize = 1;
        for (input_fields, 0..) |f, i| {
            if (f.default_value) |value| if (@as(FieldType, value) != f.field_type) return error.InvalidFieldDefault;
            const f_align = f.field_type.alignment();
            if (f_align > max_align) max_align = f_align;
            cursor = std.mem.alignForward(usize, cursor, f_align);

            const fname_copy = try self.allocator.dupe(u8, f.name);
            errdefer self.allocator.free(fname_copy);
            fields[i] = .{
                .name = fname_copy,
                .field_type = f.field_type,
                .offset = cursor,
                .default_value = f.default_value,
                .persisted = f.persisted,
                .metadata = try f.metadata.clone(self.allocator),
            };
            initialized_fields += 1;
            cursor += f.field_type.byteSize();
        }
        const total_size = std.mem.alignForward(usize, cursor, max_align);

        const full_name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ namespace, name });
        errdefer self.allocator.free(full_name);

        const schema = ComponentSchema{
            .schema_id = schema_id,
            .stable_id = computeStableId(namespace, name),
            .component_type_id = pool_id,
            .owner_id = owner_id,
            .namespace = ns_copy,
            .name = name_copy,
            .version = version,
            .storage = storage,
            .byte_size = total_size,
            .fields = fields,
        };

        try self.schemas.ensureUnusedCapacity(self.allocator, 1);
        try self.name_to_schema.ensureUnusedCapacity(self.allocator, 1);
        try self.latest_version.ensureUnusedCapacity(self.allocator, 1);
        try self.stable_names.ensureUnusedCapacity(self.allocator, 1);

        const lv = self.latest_version.getOrPutAssumeCapacity(schema.stable_id);
        const is_latest = !lv.found_existing or lv.value_ptr.* <= version;
        if (is_latest) lv.value_ptr.* = version;
        if (is_latest) self.stable_names.putAssumeCapacity(schema.stable_id, schema_id);
        self.schemas.putAssumeCapacity(schema_id, schema);
        if (is_latest) {
            if (self.name_to_schema.getPtr(full_name)) |existing_sid| {
                existing_sid.* = schema_id;
                self.allocator.free(full_name);
            } else {
                self.name_to_schema.putAssumeCapacity(full_name, schema_id);
            }
        } else {
            self.allocator.free(full_name);
        }
        return schema;
    }

    /// Pool id of a schema whose component is keyed by its `namespace.name` string.
    fn dynamicNameTypeId(allocator: std.mem.Allocator, namespace: []const u8, name: []const u8) !world_mod.ComponentTypeId {
        const full_name = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ namespace, name });
        defer allocator.free(full_name);
        return world_mod.World.dynamicTypeId(full_name);
    }

    fn schemaMatches(
        existing: ComponentSchema,
        owner_id: u64,
        namespace: []const u8,
        name: []const u8,
        version: u32,
        storage: StoragePolicy,
        component_type_id: world_mod.ComponentTypeId,
        fields: []const FieldDescriptor,
    ) bool {
        if (existing.owner_id != owner_id or existing.version != version or existing.storage != storage or
            existing.component_type_id != component_type_id or
            !std.mem.eql(u8, existing.namespace, namespace) or !std.mem.eql(u8, existing.name, name) or
            existing.fields.len != fields.len)
        {
            return false;
        }
        var cursor: usize = 0;
        var max_align: usize = 1;
        for (fields, 0..) |field, index| {
            const alignment = field.field_type.alignment();
            max_align = @max(max_align, alignment);
            cursor = std.mem.alignForward(usize, cursor, alignment);
            const registered = existing.fields[index];
            if (registered.field_type != field.field_type or registered.offset != cursor or
                !std.mem.eql(u8, registered.name, field.name) or registered.persisted != field.persisted or
                !std.meta.eql(registered.default_value, field.default_value)) return false;
            cursor += field.field_type.byteSize();
        }
        return existing.byte_size == std.mem.alignForward(usize, cursor, max_align);
    }

    /// Unregisters schemas and migrations registered under `owner_id` and frees their metadata.
    /// Returns the number of schemas removed. Passing `owner_id == 0` is a no-op.
    pub fn unregisterByOwner(self: *TypeRegistry, owner_id: u64) usize {
        if (owner_id == 0) return 0;

        var removed_count: usize = 0;
        while (true) {
            var owned_id: ?SchemaId = null;
            var schema_it = self.schemas.iterator();
            while (schema_it.next()) |entry| {
                if (entry.value_ptr.owner_id == owner_id) {
                    owned_id = entry.key_ptr.*;
                    break;
                }
            }
            const sid = owned_id orelse break;
            if (self.schemas.fetchRemove(sid)) |kv| {
                self.freeSchemaEntry(kv.value);
                removed_count += 1;
            }
        }

        // Remove migrations without allocating a temporary key list. Restarting the iterator
        // after each removal avoids invalidating a live hash-map iterator during owner cleanup.
        while (true) {
            var owned_key: ?MigrationKey = null;
            var migration_it = self.migrations.iterator();
            while (migration_it.next()) |entry| {
                if (entry.value_ptr.owner_id == owner_id) {
                    owned_key = entry.key_ptr.*;
                    break;
                }
            }
            const key = owned_key orelse break;
            _ = self.migrations.fetchRemove(key);
        }

        self.rebuildSchemaIndexes();
        return removed_count;
    }

    /// Removes the single schema `schema_id` and frees its metadata. Other schemas, including those of
    /// the same owner, and all migrations stay registered. Returns false when no such schema exists.
    /// Used to roll back a registration that created the schema before a later step failed.
    pub fn unregisterSchema(self: *TypeRegistry, schema_id: SchemaId) bool {
        const removed = self.schemas.fetchRemove(schema_id) orelse return false;
        self.freeSchemaEntry(removed.value);
        self.rebuildSchemaIndexes();
        return true;
    }

    fn freeSchemaEntry(self: *TypeRegistry, schema: ComponentSchema) void {
        self.allocator.free(schema.namespace);
        self.allocator.free(schema.name);
        for (schema.fields) |f| {
            f.metadata.deinit(self.allocator);
            self.allocator.free(f.name);
        }
        self.allocator.free(schema.fields);
    }

    /// Recomputes the latest-version, stable-name and name indexes from the remaining schemas. The
    /// maps only shrink, so the capacity reserved at registration is reused and nothing allocates.
    fn rebuildSchemaIndexes(self: *TypeRegistry) void {
        self.latest_version.clearRetainingCapacity();
        self.stable_names.clearRetainingCapacity();
        var rem_it = self.schemas.valueIterator();
        while (rem_it.next()) |schema| {
            const lv = self.latest_version.getOrPutAssumeCapacity(schema.stable_id);
            if (!lv.found_existing or lv.value_ptr.* < schema.version) {
                lv.value_ptr.* = schema.version;
                self.stable_names.putAssumeCapacity(schema.stable_id, schema.schema_id);
            }
        }
        while (true) {
            var stale_name: ?[]const u8 = null;
            var name_it = self.name_to_schema.iterator();
            while (name_it.next()) |entry| {
                if (!self.schemas.contains(entry.value_ptr.*)) {
                    stale_name = entry.key_ptr.*;
                    break;
                }
            }
            const key = stale_name orelse break;
            var fallback: ?ComponentSchema = null;
            var schema_it = self.schemas.valueIterator();
            while (schema_it.next()) |schema| {
                if (!fullNameEquals(key, schema.namespace, schema.name)) continue;
                if (fallback == null or fallback.?.version < schema.version) fallback = schema.*;
            }
            if (fallback) |schema| {
                self.name_to_schema.getPtr(key).?.* = schema.schema_id;
            } else {
                _ = self.name_to_schema.remove(key);
                self.allocator.free(key);
            }
        }
    }

    /// Registers the upgrade from `from_version` to `from_version + 1` of `namespace.name`.
    pub fn registerMigration(self: *TypeRegistry, namespace: []const u8, name: []const u8, from_version: u32, func: MigrationFn) !void {
        try self.registerMigrationWithOwner(0, namespace, name, from_version, func);
    }

    /// Registers an owner-tracked migration from `from_version` to `from_version + 1`.
    pub fn registerMigrationWithOwner(self: *TypeRegistry, owner_id: u64, namespace: []const u8, name: []const u8, from_version: u32, func: MigrationFn) !void {
        const key = MigrationKey{ .stable_id = computeStableId(namespace, name), .from_version = from_version };
        if (self.migrations.get(key)) |existing| {
            if (existing.owner_id == owner_id and existing.func == func) return;
            return error.MigrationConflict;
        }
        try self.migrations.put(self.allocator, key, .{
            .owner_id = owner_id,
            .func = func,
        });
    }

    /// Looks up the schema of a specific version of the type with `stable_id`.
    pub fn getVersion(self: *const TypeRegistry, stable_id: StableTypeId, version: u32) ?ComponentSchema {
        const any_sid = self.stable_names.get(stable_id) orelse return null;
        const any = self.schemas.get(any_sid) orelse return null;
        return self.schemas.get(computeSchemaId(any.namespace, any.name, version));
    }

    /// Returns the newest registered schema of `namespace.name`, or null if none is registered.
    pub fn getLatest(self: *const TypeRegistry, namespace: []const u8, name: []const u8) ?ComponentSchema {
        const stable = computeStableId(namespace, name);
        const v = self.latest_version.get(stable) orelse return null;
        return self.getVersion(stable, v);
    }

    /// Size of the canonical (little-endian, unpadded) encoding of `schema`'s persisted fields.
    pub fn encodedPayloadSize(schema: ComponentSchema) usize {
        var n: usize = 0;
        for (schema.fields) |f| {
            if (f.persisted) n += f.field_type.byteSize();
        }
        return n;
    }

    fn encodedWorldPayloadSize(schema: ComponentSchema) usize {
        var n: usize = 0;
        for (schema.fields) |field| {
            if (!field.persisted) continue;
            n += if (field.field_type == .entity_ref_t) @sizeOf(world_mod.EntityGuid) else field.field_type.byteSize();
        }
        return n;
    }

    const header_size = 16 + 4 + 4;

    /// Appends the portable encoding of one component: `stable_id (u128) | version (u32) |
    /// payload_len (u32) | fields...` with every field little-endian and unpadded, so files are
    /// independent of host layout, alignment, and Zig type names.
    pub fn encodeComponent(allocator: std.mem.Allocator, schema: ComponentSchema, bytes: []const u8, out: *std.ArrayList(u8)) !void {
        return encodeComponentInternal(allocator, schema, bytes, out, null);
    }

    const WorldEncodeContext = struct {
        world: *const world_mod.World,
        owner: world_mod.EntityHandle,
    };

    /// Encodes one reflected component for a world snapshot, storing entity references as persistent GUIDs.
    pub fn encodeWorldComponent(
        allocator: std.mem.Allocator,
        world: *const world_mod.World,
        owner: world_mod.EntityHandle,
        schema: ComponentSchema,
        bytes: []const u8,
        out: *std.ArrayList(u8),
    ) !void {
        return encodeComponentInternal(allocator, schema, bytes, out, .{ .world = world, .owner = owner });
    }

    fn encodeComponentInternal(
        allocator: std.mem.Allocator,
        schema: ComponentSchema,
        bytes: []const u8,
        out: *std.ArrayList(u8),
        world_context: ?WorldEncodeContext,
    ) !void {
        if (bytes.len < schema.byte_size) return error.BufferTooSmall;
        const payload_len = if (world_context != null) encodedWorldPayloadSize(schema) else encodedPayloadSize(schema);
        try out.ensureUnusedCapacity(allocator, header_size + payload_len);
        var hdr: [header_size]u8 = undefined;
        std.mem.writeInt(u128, hdr[0..16], schema.stable_id, .little);
        std.mem.writeInt(u32, hdr[16..20], schema.version, .little);
        std.mem.writeInt(u32, hdr[20..24], @intCast(payload_len), .little);
        out.appendSliceAssumeCapacity(&hdr);
        for (schema.fields) |f| {
            if (!f.persisted) continue;
            const slot = bytes[f.offset .. f.offset + f.field_type.byteSize()];
            switch (f.field_type) {
                .bool_t => out.appendAssumeCapacity(if (slot[0] != 0) 1 else 0),
                .i32_t, .u32_t, .f32_t, .enum_u32_t => out.appendSliceAssumeCapacity(&toLe(u32, slot)),
                .i64_t, .u64_t, .f64_t, .asset_ref_t => out.appendSliceAssumeCapacity(&toLe(u64, slot)),
                .entity_ref_t => {
                    const eh = std.mem.bytesToValue(world_mod.EntityHandle, slot[0..@sizeOf(world_mod.EntityHandle)]);
                    if (world_context) |context| {
                        var guid: world_mod.EntityGuid = 0;
                        if (eh.isValid()) {
                            guid = context.world.getGuid(eh) orelse return error.InvalidEntityReference;
                        } else if (context.world.getGuid(context.owner)) |owner_guid| {
                            guid = context.world.pendingEntityReference(owner_guid, schema.component_type_id, f.offset) orelse 0;
                        }
                        var buf: [@sizeOf(world_mod.EntityGuid)]u8 = undefined;
                        std.mem.writeInt(world_mod.EntityGuid, &buf, guid, .little);
                        out.appendSliceAssumeCapacity(&buf);
                    } else {
                        var buf: [@sizeOf(world_mod.EntityHandle)]u8 = undefined;
                        std.mem.writeInt(u32, buf[0..4], eh.index, .little);
                        std.mem.writeInt(u32, buf[4..8], eh.generation, .little);
                        out.appendSliceAssumeCapacity(&buf);
                    }
                },
                .vec2_t, .vec3_t, .vec4_t => {
                    var i: usize = 0;
                    while (i < slot.len) : (i += 4) out.appendSliceAssumeCapacity(&toLe(u32, slot[i..][0..4]));
                },
                .fixed_str64_t => out.appendSliceAssumeCapacity(slot),
            }
        }
    }

    fn toLe(comptime T: type, slot: []const u8) [@sizeOf(T)]u8 {
        var out: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &out, std.mem.readInt(T, slot[0..@sizeOf(T)], @import("builtin").cpu.arch.endian()), .little);
        return out;
    }

    /// A decoded component upgraded to the latest registered schema version.
    pub const Decoded = struct {
        schema: ComponentSchema,
        /// Component bytes in the host layout of `schema` (free with the decode allocator).
        bytes: []u8,
        /// Bytes consumed from the input.
        consumed: usize,
    };

    /// One GUID-based reference decoded from a world component.
    pub const DecodedEntityReference = struct {
        field_name: []const u8,
        target_guid: world_mod.EntityGuid,
        field_offset: usize,
    };

    /// Component bytes plus persistent references found in its world-snapshot payload.
    pub const DecodedWorldComponent = struct {
        component: Decoded,
        references: []DecodedEntityReference,
    };

    /// Decodes one component written by `encodeComponent`, then applies registered migrations until
    /// it reaches the latest version. Errors: `UnknownSchema`, `SchemaTooNew` (data is newer than
    /// this build), `MissingMigration`, `PayloadTruncated`, `PayloadSizeMismatch`.
    pub fn decodeComponent(self: *const TypeRegistry, allocator: std.mem.Allocator, data: []const u8) !Decoded {
        return self.decodeComponentInternal(allocator, data, false, null);
    }

    /// Decodes a world-snapshot component with entity references represented by persistent GUIDs.
    pub fn decodeWorldComponent(self: *const TypeRegistry, allocator: std.mem.Allocator, data: []const u8) !DecodedWorldComponent {
        var wire_references: std.ArrayList(DecodedEntityReference) = .empty;
        defer wire_references.deinit(allocator);
        const decoded = try self.decodeComponentInternal(allocator, data, true, &wire_references);
        errdefer allocator.free(decoded.bytes);

        var references: std.ArrayList(DecodedEntityReference) = .empty;
        errdefer references.deinit(allocator);
        for (wire_references.items) |wire_reference| {
            var latest_field: ?FieldDescriptor = null;
            for (decoded.schema.fields) |field| {
                if (std.mem.eql(u8, field.name, wire_reference.field_name)) {
                    latest_field = field;
                    break;
                }
            }
            const field = latest_field orelse return error.MigrationRemovedEntityReference;
            if (field.field_type != .entity_ref_t) return error.MigrationChangedEntityReferenceType;
            try references.append(allocator, .{
                .field_name = field.name,
                .target_guid = wire_reference.target_guid,
                .field_offset = field.offset,
            });
        }
        return .{ .component = decoded, .references = try references.toOwnedSlice(allocator) };
    }

    fn decodeComponentInternal(
        self: *const TypeRegistry,
        allocator: std.mem.Allocator,
        data: []const u8,
        world_entity_refs: bool,
        wire_references: ?*std.ArrayList(DecodedEntityReference),
    ) !Decoded {
        if (data.len < header_size) return error.PayloadTruncated;
        const stable_id = std.mem.readInt(u128, data[0..16], .little);
        const version = std.mem.readInt(u32, data[16..20], .little);
        const payload_len: usize = std.mem.readInt(u32, data[20..24], .little);
        if (data.len < header_size + payload_len) return error.PayloadTruncated;
        const payload = data[header_size .. header_size + payload_len];

        const latest = self.latest_version.get(stable_id) orelse return error.UnknownSchema;
        if (version > latest) return error.SchemaTooNew;
        var schema = self.getVersion(stable_id, version) orelse return error.UnknownSchema;
        if (payload.len != (if (world_entity_refs) encodedWorldPayloadSize(schema) else encodedPayloadSize(schema))) return error.PayloadSizeMismatch;

        var bytes = try allocator.alloc(u8, schema.byte_size);
        errdefer allocator.free(bytes);
        @memset(bytes, 0);
        var cursor: usize = 0;
        for (schema.fields) |f| {
            if (!f.persisted) continue;
            const sz = f.field_type.byteSize();
            const dst = bytes[f.offset .. f.offset + sz];
            const wire_size = if (world_entity_refs and f.field_type == .entity_ref_t) @sizeOf(world_mod.EntityGuid) else sz;
            if (cursor > payload.len or payload.len - cursor < wire_size) return error.PayloadTruncated;
            const src = payload[cursor .. cursor + wire_size];
            switch (f.field_type) {
                .bool_t => dst[0] = if (src[0] != 0) 1 else 0,
                .i32_t, .u32_t, .f32_t, .enum_u32_t => fromLe(u32, dst, src),
                .i64_t, .u64_t, .f64_t, .asset_ref_t => fromLe(u64, dst, src),
                .entity_ref_t => {
                    const eh = if (world_entity_refs) world_mod.EntityHandle.invalid else world_mod.EntityHandle{
                        .index = std.mem.readInt(u32, src[0..4], .little),
                        .generation = std.mem.readInt(u32, src[4..8], .little),
                    };
                    @memcpy(dst, std.mem.asBytes(&eh));
                    if (world_entity_refs) try wire_references.?.append(allocator, .{
                        .field_name = f.name,
                        .target_guid = std.mem.readInt(world_mod.EntityGuid, src[0..@sizeOf(world_mod.EntityGuid)], .little),
                        .field_offset = f.offset,
                    });
                },
                .vec2_t, .vec3_t, .vec4_t => {
                    var i: usize = 0;
                    while (i < sz) : (i += 4) fromLe(u32, dst[i..][0..4], src[i..][0..4]);
                },
                .fixed_str64_t => @memcpy(dst, src),
            }
            cursor += wire_size;
        }

        try restoreNonPersisted(schema, bytes);
        var v = version;
        while (v < latest) : (v += 1) {
            const migration = self.migrations.get(.{ .stable_id = stable_id, .from_version = v }) orelse return error.MissingMigration;
            const upgraded = try migration.func(allocator, bytes);
            allocator.free(bytes);
            bytes = upgraded;
            schema = self.getVersion(stable_id, v + 1) orelse return error.UnknownSchema;
            // The errdefer above frees `bytes` on this path, so it is not freed here.
            if (bytes.len != schema.byte_size) return error.PayloadSizeMismatch;
            try restoreNonPersisted(schema, bytes);
        }
        return .{ .schema = schema, .bytes = bytes, .consumed = header_size + payload_len };
    }

    /// Writes the default of every non-persisted field of `schema` into `bytes`. Decoded components
    /// therefore never keep zeroes or migrated bytes where the stored payload had no value.
    fn restoreNonPersisted(schema: ComponentSchema, bytes: []u8) !void {
        for (schema.fields) |f| {
            if (f.persisted) continue;
            if (f.default_value) |value| try setField(schema, bytes, f.name, value);
        }
    }

    fn fromLe(comptime T: type, dst: []u8, src: []const u8) void {
        std.mem.writeInt(T, dst[0..@sizeOf(T)], std.mem.readInt(T, src[0..@sizeOf(T)], .little), @import("builtin").cpu.arch.endian());
    }

    pub fn getByName(self: *const TypeRegistry, full_name: []const u8) ?ComponentSchema {
        const sid = self.name_to_schema.get(full_name) orelse return null;
        return self.schemas.get(sid);
    }

    pub fn getById(self: *const TypeRegistry, schema_id: SchemaId) ?ComponentSchema {
        return self.schemas.get(schema_id);
    }

    pub fn setField(schema: ComponentSchema, bytes: []u8, field_name: []const u8, value: FieldValue) !void {
        if (bytes.len < schema.byte_size) return error.BufferTooSmall;
        for (schema.fields) |f| {
            if (!std.mem.eql(u8, f.name, field_name)) continue;
            if (@as(FieldType, value) != f.field_type) return error.FieldTypeMismatch;
            const slot = bytes[f.offset .. f.offset + f.field_type.byteSize()];
            switch (value) {
                .bool_t => |v| slot[0] = if (v) 1 else 0,
                .i32_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .i64_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .u32_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .u64_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .f32_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .f64_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .vec2_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .vec3_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .vec4_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .enum_u32_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .entity_ref_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .asset_ref_t => |v| @memcpy(slot, std.mem.asBytes(&v)),
                .fixed_str64_t => |v| @memcpy(slot, &v),
            }
            return;
        }
        return error.FieldNotFound;
    }

    /// `setField` for tools: also refuses fields that are read-only (`ReadOnlyField`) or not editable (`NotEditable`),
    /// numbers outside `min` and `max` or not finite (`OutOfRange`), and unknown enum values (`UnknownVariant`).
    /// `bytes` is unchanged on error.
    pub fn setFieldChecked(schema: ComponentSchema, bytes: []u8, field_name: []const u8, value: FieldValue) !void {
        const field = for (schema.fields) |*candidate| {
            if (std.mem.eql(u8, candidate.name, field_name)) break candidate;
        } else return error.FieldNotFound;
        const rules = field.metadata;
        if (rules.read_only) return error.ReadOnlyField;
        if (!rules.editable) return error.NotEditable;
        const number: ?f64 = switch (value) {
            .i32_t => |v| @floatFromInt(v),
            .i64_t => |v| @floatFromInt(v),
            .u32_t => |v| @floatFromInt(v),
            .u64_t => |v| @floatFromInt(v),
            .f32_t => |v| v,
            .f64_t => |v| v,
            else => null,
        };
        if (number) |v| {
            if (!std.math.isFinite(v)) return error.OutOfRange;
            if (rules.min) |lo| if (v < lo) return error.OutOfRange;
            if (rules.max) |hi| if (v > hi) return error.OutOfRange;
        }
        switch (value) {
            inline .vec2_t, .vec3_t, .vec4_t => |v| for (v) |component| if (!std.math.isFinite(component)) return error.OutOfRange,
            .enum_u32_t => |v| if (rules.enum_values.len > 0) {
                for (rules.enum_values) |entry| {
                    if (entry.value == v) break;
                } else return error.UnknownVariant;
            },
            else => {},
        }
        try setField(schema, bytes, field_name, value);
    }

    pub fn getField(schema: ComponentSchema, bytes: []const u8, field_name: []const u8) !FieldValue {
        if (bytes.len < schema.byte_size) return error.BufferTooSmall;
        for (schema.fields) |f| {
            if (!std.mem.eql(u8, f.name, field_name)) continue;
            const slot = bytes[f.offset .. f.offset + f.field_type.byteSize()];
            return switch (f.field_type) {
                .bool_t => .{ .bool_t = slot[0] != 0 },
                .i32_t => .{ .i32_t = std.mem.bytesToValue(i32, slot[0..4]) },
                .i64_t => .{ .i64_t = std.mem.bytesToValue(i64, slot[0..8]) },
                .u32_t => .{ .u32_t = std.mem.bytesToValue(u32, slot[0..4]) },
                .u64_t => .{ .u64_t = std.mem.bytesToValue(u64, slot[0..8]) },
                .f32_t => .{ .f32_t = std.mem.bytesToValue(f32, slot[0..4]) },
                .f64_t => .{ .f64_t = std.mem.bytesToValue(f64, slot[0..8]) },
                .vec2_t => .{ .vec2_t = std.mem.bytesToValue([2]f32, slot[0..8]) },
                .vec3_t => .{ .vec3_t = std.mem.bytesToValue([3]f32, slot[0..12]) },
                .vec4_t => .{ .vec4_t = std.mem.bytesToValue([4]f32, slot[0..16]) },
                .enum_u32_t => .{ .enum_u32_t = std.mem.bytesToValue(u32, slot[0..4]) },
                .entity_ref_t => .{ .entity_ref_t = std.mem.bytesToValue(world_mod.EntityHandle, slot[0..8]) },
                .asset_ref_t => .{ .asset_ref_t = std.mem.bytesToValue(u64, slot[0..8]) },
                .fixed_str64_t => .{ .fixed_str64_t = slot[0..64].* },
            };
        }
        return error.FieldNotFound;
    }

    /// Initializes reflected component storage with declared field defaults and zeroes elsewhere.
    pub fn initializeComponentBytes(schema: ComponentSchema, bytes: []u8) !void {
        if (bytes.len < schema.byte_size) return error.BufferTooSmall;
        @memset(bytes[0..schema.byte_size], 0);
        for (schema.fields) |field| {
            if (field.default_value) |value| try setField(schema, bytes, field.name, value);
        }
    }

    pub const WorldDeserializeOptions = struct {
        unknown_policy: enum { error_on_unknown, skip_unknown } = .error_on_unknown,
    };

    /// Selects entities and reflected component types for a portable world snapshot.
    pub const WorldSerializeOptions = struct {
        /// Null serializes every visible entity; an explicit slice preserves its order.
        entities: ?[]const world_mod.EntityHandle = null,
        /// Includes query-hidden staged entities when explicitly selecting their handles.
        include_hidden_entities: bool = false,
        /// Null includes all registered latest schemas; an empty slice includes none.
        included_types: ?[]const StableTypeId = null,
        /// Excluded types are applied after `included_types`.
        excluded_types: []const StableTypeId = &.{},
    };

    const world_magic = "ZENGYWLD";
    const world_format_version: u32 = 3;
    const world_header_size: usize = 32;
    const world_entity_header_size: usize = 28;

    /// Serializes all alive entities, persistent GUIDs, and reflected components from `world`
    /// into a portable, endian-independent binary stream.
    pub fn serializeWorld(self: *const TypeRegistry, allocator: std.mem.Allocator, world: *const world_mod.World, out: *std.ArrayList(u8)) !void {
        return self.serializeWorldFiltered(allocator, world, out, .{});
    }

    /// Serializes a selected entity subset and component schema subset as a portable snapshot.
    /// Invalid or repeated entity handles are rejected before bytes are appended.
    pub fn serializeWorldFiltered(
        self: *const TypeRegistry,
        allocator: std.mem.Allocator,
        world: *const world_mod.World,
        out: *std.ArrayList(u8),
        opts: WorldSerializeOptions,
    ) !void {
        const output_start = out.items.len;
        errdefer out.items.len = output_start;

        var alive_entities: std.ArrayList(world_mod.EntityHandle) = .empty;
        defer alive_entities.deinit(allocator);

        if (opts.entities) |selected| {
            if (selected.len <= 16) {
                for (selected, 0..) |entity, index| {
                    if (!(if (opts.include_hidden_entities) world.isAlive(entity) else world.isVisible(entity))) return error.InvalidEntityHandle;
                    for (selected[0..index]) |previous| {
                        if (std.meta.eql(previous, entity)) return error.DuplicateEntity;
                    }
                }
            } else {
                var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
                defer seen.deinit(allocator);
                try seen.ensureTotalCapacity(allocator, @intCast(selected.len));
                for (selected) |entity| {
                    if (!(if (opts.include_hidden_entities) world.isAlive(entity) else world.isVisible(entity))) return error.InvalidEntityHandle;
                    const entry = try seen.getOrPut(allocator, entity.toU64());
                    if (entry.found_existing) return error.DuplicateEntity;
                }
            }
            for (selected) |entity| {
                try alive_entities.append(allocator, entity);
            }
        } else {
            for (world.generations.items, 0..) |gen, idx| {
                const h = world_mod.EntityHandle{ .index = @intCast(idx), .generation = gen };
                if (world.isVisible(h)) try alive_entities.append(allocator, h);
            }
        }

        var latest_schemas: std.ArrayList(ComponentSchema) = .empty;
        defer latest_schemas.deinit(allocator);
        var st_it = self.latest_version.iterator();
        while (st_it.next()) |kv| {
            if (self.getVersion(kv.key_ptr.*, kv.value_ptr.*)) |s| {
                try latest_schemas.append(allocator, s);
            }
        }

        var hdr: [world_header_size]u8 = @splat(0);
        @memcpy(hdr[0..8], world_magic);
        std.mem.writeInt(u32, hdr[8..12], world_format_version, .little);
        std.mem.writeInt(u32, hdr[12..16], @intCast(alive_entities.items.len), .little);
        std.mem.writeInt(u128, hdr[16..32], world.guidHighWatermark(), .little);
        try out.appendSlice(allocator, &hdr);

        for (alive_entities.items) |h| {
            var ehdr: [world_entity_header_size]u8 = @splat(0);
            std.mem.writeInt(u32, ehdr[0..4], h.index, .little);
            std.mem.writeInt(u32, ehdr[4..8], h.generation, .little);
            const guid = world.getGuid(h) orelse return error.MissingEntityGuid;
            std.mem.writeInt(u128, ehdr[12..28], guid, .little);

            const count_pos = out.items.len + 8;
            std.mem.writeInt(u32, ehdr[8..12], 0, .little);
            try out.appendSlice(allocator, &ehdr);

            var comp_count: u32 = 0;
            for (latest_schemas.items) |schema| {
                if (opts.included_types) |included| {
                    if (!containsStableType(included, schema.stable_id)) continue;
                }
                if (containsStableType(opts.excluded_types, schema.stable_id)) continue;
                const pool = world.pools.get(schema.component_type_id) orelse continue;
                const bytes = pool.getBytesConst(h) orelse continue;
                try encodeWorldComponent(allocator, world, h, schema, bytes, out);
                comp_count += 1;
            }
            std.mem.writeInt(u32, out.items[count_pos..][0..4], comp_count, .little);
        }
    }

    /// Deserializes the current world snapshot format. Entity references resolve by persistent GUID;
    /// targets absent from this snapshot stay pending until their region is loaded.
    pub fn deserializeWorld(
        self: *const TypeRegistry,
        allocator: std.mem.Allocator,
        world: *world_mod.World,
        data: []const u8,
        opts: WorldDeserializeOptions,
    ) !usize {
        if (data.len < world_header_size) return error.PayloadTruncated;
        if (!std.mem.eql(u8, data[0..8], world_magic)) return error.InvalidWorldHeader;
        const fmt_ver = std.mem.readInt(u32, data[8..12], .little);
        if (fmt_ver != world_format_version) return error.UnsupportedWorldVersion;
        const entity_count: usize = std.mem.readInt(u32, data[12..16], .little);
        const next_guid_floor = std.mem.readInt(u128, data[16..32], .little);

        var cursor: usize = world_header_size;
        var seen_entity_keys: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen_entity_keys.deinit(allocator);
        var guid_to_entity: std.AutoHashMapUnmanaged(world_mod.EntityGuid, world_mod.EntityHandle) = .empty;
        defer guid_to_entity.deinit(allocator);
        var spawned_entities: std.ArrayList(world_mod.EntityHandle) = .empty;
        defer spawned_entities.deinit(allocator);
        var guid_records: std.ArrayList(world_mod.World.GuidRestoreRecord) = .empty;
        defer guid_records.deinit(allocator);
        var pending_references: std.ArrayList(world_mod.World.PendingEntityReference) = .empty;
        defer pending_references.deinit(allocator);
        const original_pending_count = world.pending_entity_references.items.len;
        try spawned_entities.ensureTotalCapacity(allocator, @intCast(entity_count));
        try guid_records.ensureTotalCapacity(allocator, @intCast(entity_count));
        try seen_entity_keys.ensureTotalCapacity(allocator, @intCast(entity_count));
        const guid_capacity = std.math.add(usize, world.entity_count, entity_count) catch return error.EntityCapacityExceeded;
        try guid_to_entity.ensureTotalCapacity(allocator, @intCast(guid_capacity));
        for (world.alive_flags.items, 0..) |alive, index| {
            if (!alive) continue;
            const existing = world_mod.EntityHandle{ .index = @intCast(index), .generation = world.generations.items[index] };
            const guid = world.getGuid(existing) orelse return error.MissingEntityGuid;
            const entry = try guid_to_entity.getOrPut(allocator, guid);
            if (entry.found_existing) return error.DuplicateEntityGuid;
            entry.value_ptr.* = existing;
        }
        errdefer {
            // Truncate first: a despawn can drop references, so the original count only holds before it.
            world.pending_entity_references.items.len = original_pending_count;
            for (spawned_entities.items) |entity| _ = world.despawn(entity) catch {};
        }

        // Pass 1: allocate all entities and build persistent identity maps.
        var scan_cursor = cursor;
        for (0..entity_count) |_| {
            if (scan_cursor > data.len or data.len - scan_cursor < world_entity_header_size) return error.PayloadTruncated;
            const old_idx = std.mem.readInt(u32, data[scan_cursor..][0..4], .little);
            const old_gen = std.mem.readInt(u32, data[scan_cursor + 4 ..][0..4], .little);
            const comp_count: usize = std.mem.readInt(u32, data[scan_cursor + 8 ..][0..4], .little);
            const key = (@as(u64, old_gen) << 32) | old_idx;
            const old_key_entry = try seen_entity_keys.getOrPut(allocator, key);
            if (old_key_entry.found_existing) return error.DuplicateEntity;
            const guid = std.mem.readInt(world_mod.EntityGuid, data[scan_cursor + 12 ..][0..16], .little);
            scan_cursor += world_entity_header_size;
            const new_h = try world.spawn();
            spawned_entities.appendAssumeCapacity(new_h);
            const guid_entry = try guid_to_entity.getOrPut(allocator, guid);
            if (guid_entry.found_existing) return error.DuplicateEntityGuid;
            guid_entry.value_ptr.* = new_h;
            guid_records.appendAssumeCapacity(.{ .entity = new_h, .guid = guid });
            for (0..comp_count) |_| {
                if (scan_cursor > data.len or data.len - scan_cursor < header_size) return error.PayloadTruncated;
                const plen: usize = std.mem.readInt(u32, data[scan_cursor + 20 ..][0..4], .little);
                if (data.len - scan_cursor - header_size < plen) return error.PayloadTruncated;
                scan_cursor += header_size + plen;
            }
        }
        if (scan_cursor != data.len) return error.TrailingWorldData;

        // Pass 2: decode components, resolve resident targets, and retain unloaded references.
        for (0..entity_count) |_| {
            const comp_count: usize = std.mem.readInt(u32, data[cursor + 8 ..][0..4], .little);
            const owner_guid = std.mem.readInt(world_mod.EntityGuid, data[cursor + 12 ..][0..16], .little);
            const target_h = guid_to_entity.get(owner_guid).?;
            cursor += world_entity_header_size;

            for (0..comp_count) |_| {
                const decoded = self.decodeWorldComponent(allocator, data[cursor..]) catch |err| switch (err) {
                    error.UnknownSchema => {
                        if (opts.unknown_policy == .skip_unknown) {
                            const plen: usize = std.mem.readInt(u32, data[cursor + 20 ..][0..4], .little);
                            cursor += header_size + plen;
                            continue;
                        }
                        return err;
                    },
                    else => return err,
                };
                defer allocator.free(decoded.component.bytes);
                defer allocator.free(decoded.references);
                cursor += decoded.component.consumed;

                for (decoded.references) |reference| {
                    const slot = decoded.component.bytes[reference.field_offset .. reference.field_offset + @sizeOf(world_mod.EntityHandle)];
                    if (reference.target_guid == 0) continue;
                    if (guid_to_entity.get(reference.target_guid)) |new_ref| {
                        @memcpy(slot, std.mem.asBytes(&new_ref));
                    } else {
                        try pending_references.append(allocator, .{
                            .owner_guid = owner_guid,
                            .target_guid = reference.target_guid,
                            .component_type_id = decoded.component.schema.component_type_id,
                            .field_offset = reference.field_offset,
                        });
                    }
                }
                try world.setRaw(target_h, decoded.component.schema.component_type_id, decoded.component.bytes);
            }
        }
        try world.appendPendingEntityReferences(pending_references.items);
        try world.restoreGuids(guid_records.items, next_guid_floor);
        return entity_count;
    }
};

fn fullNameEquals(full_name: []const u8, namespace: []const u8, name: []const u8) bool {
    return full_name.len == namespace.len + 1 + name.len and
        std.mem.startsWith(u8, full_name, namespace) and
        full_name[namespace.len] == '.' and
        std.mem.eql(u8, full_name[namespace.len + 1 ..], name);
}

fn containsStableType(ids: []const StableTypeId, id: StableTypeId) bool {
    for (ids) |candidate| if (candidate == id) return true;
    return false;
}

fn identityMigration(allocator: std.mem.Allocator, old_bytes: []const u8) ![]u8 {
    return allocator.dupe(u8, old_bytes);
}

fn alternateIdentityMigration(allocator: std.mem.Allocator, old_bytes: []const u8) ![]u8 {
    return allocator.dupe(u8, old_bytes);
}

test "schema registrations reject conflicting layouts and preserve the latest version index" {
    const testing = std.testing;
    var registry = TypeRegistry.init(testing.allocator);
    defer registry.deinit();

    const base_fields = [_]FieldDescriptor{.{ .name = "value", .field_type = .u32_t }};
    const changed_fields = [_]FieldDescriptor{.{ .name = "other", .field_type = .u64_t }};
    const v2 = try registry.registerSchema("audit", "Value", 2, .blittable, &base_fields);
    _ = try registry.registerSchema("audit", "Value", 1, .blittable, &base_fields);
    try testing.expectEqual(@as(u32, 2), registry.getLatest("audit", "Value").?.version);
    try testing.expectEqual(v2.schema_id, registry.getByName("audit.Value").?.schema_id);

    const owned_v3 = try registry.registerSchemaWithOwner(19, "audit", "Value", 3, .blittable, &base_fields);
    try testing.expectEqual(owned_v3.schema_id, (try registry.registerSchemaWithOwner(19, "audit", "Value", 3, .blittable, &base_fields)).schema_id);
    try testing.expectError(error.SchemaConflict, registry.registerSchemaWithOwner(19, "audit", "Value", 3, .blittable, &changed_fields));
    try testing.expectError(error.SchemaConflict, registry.registerSchemaWithOwner(20, "audit", "Value", 3, .blittable, &base_fields));
    try testing.expectEqual(@as(usize, 1), registry.unregisterByOwner(19));
    try testing.expectEqual(@as(u32, 2), registry.getLatest("audit", "Value").?.version);
    try testing.expectEqual(v2.schema_id, registry.getByName("audit.Value").?.schema_id);
}

test "reflected component initialization applies validated field defaults" {
    const testing = std.testing;
    var registry = TypeRegistry.init(testing.allocator);
    defer registry.deinit();
    const schema = try registry.registerSchema("audit", "Defaults", 1, .blittable, &.{
        .{ .name = "health", .field_type = .i32_t, .default_value = .{ .i32_t = 100 } },
        .{ .name = "enabled", .field_type = .bool_t, .default_value = .{ .bool_t = true } },
    });
    var bytes: [8]u8 = undefined;
    try TypeRegistry.initializeComponentBytes(schema, &bytes);
    try testing.expectEqual(@as(i32, 100), (try TypeRegistry.getField(schema, &bytes, "health")).i32_t);
    try testing.expect((try TypeRegistry.getField(schema, &bytes, "enabled")).bool_t);
    try testing.expectError(error.InvalidFieldDefault, registry.registerSchema("audit", "Invalid", 1, .blittable, &.{
        .{ .name = "health", .field_type = .i32_t, .default_value = .{ .u32_t = 100 } },
    }));
}

test "migration key conflicts cannot silently replace existing callbacks" {
    const testing = std.testing;
    var registry = TypeRegistry.init(testing.allocator);
    defer registry.deinit();

    try registry.registerMigrationWithOwner(23, "audit", "Value", 1, identityMigration);
    try registry.registerMigrationWithOwner(23, "audit", "Value", 1, identityMigration);
    try testing.expectError(error.MigrationConflict, registry.registerMigrationWithOwner(24, "audit", "Value", 1, identityMigration));
    try testing.expectError(error.MigrationConflict, registry.registerMigrationWithOwner(23, "audit", "Value", 1, alternateIdentityMigration));
}

test "TypeRegistry owner cleanup removes owned migrations and keeps unowned schemas" {
    const testing = std.testing;
    var registry = TypeRegistry.init(testing.allocator);
    defer registry.deinit();

    const old_schema = try registry.registerSchema("test", "Versioned", 1, .blittable, &.{});
    _ = try registry.registerSchema("test", "Versioned", 2, .blittable, &.{});
    _ = try registry.registerSchemaWithOwner(17, "plugin", "Owned", 1, .blittable, &.{});
    try registry.registerMigrationWithOwner(17, "test", "Versioned", 1, identityMigration);

    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(testing.allocator);
    try TypeRegistry.encodeComponent(testing.allocator, old_schema, &.{}, &encoded);
    const decoded = try registry.decodeComponent(testing.allocator, encoded.items);
    testing.allocator.free(decoded.bytes);

    try testing.expectEqual(@as(usize, 1), registry.unregisterByOwner(17));
    try testing.expectEqual(@as(usize, 2), registry.schemas.count());
    try testing.expectEqual(@as(usize, 0), registry.migrations.count());
    try testing.expectError(error.MissingMigration, registry.decodeComponent(testing.allocator, encoded.items));

    try registry.registerMigration("test", "Versioned", 1, identityMigration);
    try testing.expectEqual(@as(usize, 0), registry.unregisterByOwner(0));
    const decoded_again = try registry.decodeComponent(testing.allocator, encoded.items);
    testing.allocator.free(decoded_again.bytes);
}
