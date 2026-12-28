//! Text form of reflected values for tools and network protocols (`core/reflection/json`).
//!
//! `write` prints a `ReflectValue` as JSON, and `parse` reads JSON back with the help of a `TypeDescriptor`, because
//! JSON alone cannot tell an integer from a float or an enum from a string.
//!
//! | Reflected value | JSON |
//! | --- | --- |
//! | boolean, integer, float | `true`, `12`, `0.5` (a float that is not finite prints as `null`) |
//! | enum | `"tag"` |
//! | optional | `null` or the value |
//! | array, struct | `[...]`, `{"field": ...}` |
//! | tagged union | `{"variant": payload}`, with `null` for a variant without payload |
//!
//! `parse` only checks what it needs to build the tree. Ranges, missing fields and policies are checked when the value
//! is applied, by `patch.applyFrom` or `native.fromValue`.

const std = @import("std");
const native = @import("native.zig");
const core_reflection = @import("../reflection.zig");

const ReflectValue = core_reflection.ReflectValue;

/// Errors of `parse`.
pub const ParseError = std.mem.Allocator.Error || error{ TypeMismatch, OutOfRange, UnknownField, UnknownVariant, DepthExceeded };

/// Writes `value` to `out`, an `std.json.Stringify` positioned where a value may start.
pub fn write(value: *const ReflectValue, out: *std.json.Stringify) std.json.Stringify.Error!void {
    switch (value.*) {
        .null => try out.write(null),
        .boolean => |v| try out.write(v),
        .signed => |v| try out.write(v),
        .unsigned => |v| try out.write(v),
        .float => |v| if (std.math.isFinite(v)) try out.write(v) else try out.write(null),
        .string => |v| try out.write(v),
        .array => |items| {
            try out.beginArray();
            for (items) |*item| try write(item, out);
            try out.endArray();
        },
        .object => |fields| {
            try out.beginObject();
            for (fields) |*field| {
                try out.objectField(field.name);
                try write(&field.value, out);
            }
            try out.endObject();
        },
        .optional => |child| if (child) |inner| try write(inner, out) else try out.write(null),
        .tagged => |tagged| {
            try out.beginObject();
            try out.objectField(tagged.tag);
            if (tagged.value) |inner| try write(inner, out) else try out.write(null);
            try out.endObject();
        },
    }
}

/// Builds the tree that `json` describes for a value of type `desc`. The caller releases it with `deinit`.
/// A variant without payload may also be given as a plain string.
pub fn parse(allocator: std.mem.Allocator, desc: *const native.TypeDescriptor, json: std.json.Value) ParseError!ReflectValue {
    return parseAt(allocator, desc, json, 0);
}

fn parseAt(allocator: std.mem.Allocator, desc: *const native.TypeDescriptor, json: std.json.Value, depth: u32) ParseError!ReflectValue {
    if (depth > native.max_depth) return error.DepthExceeded;
    switch (desc.kind) {
        .boolean => return if (json == .bool) .{ .boolean = json.bool } else error.TypeMismatch,
        .signed => switch (json) {
            .integer => |v| return .{ .signed = v },
            else => return error.TypeMismatch,
        },
        .unsigned => switch (json) {
            .integer => |v| return .{ .unsigned = std.math.cast(u64, v) orelse return error.OutOfRange },
            // Values above the signed range arrive as text.
            .number_string => |text| return .{ .unsigned = std.fmt.parseInt(u64, text, 10) catch return error.TypeMismatch },
            else => return error.TypeMismatch,
        },
        .float => switch (json) {
            .float => |v| return .{ .float = v },
            .integer => |v| return .{ .float = @floatFromInt(v) },
            else => return error.TypeMismatch,
        },
        .enumeration => {
            if (json != .string) return error.TypeMismatch;
            for (desc.enum_names) |name| if (std.mem.eql(u8, name, json.string)) return .{ .string = try allocator.dupe(u8, name) };
            return error.UnknownVariant;
        },
        .optional => {
            if (json == .null) return .{ .optional = null };
            const child = try allocator.create(ReflectValue);
            errdefer allocator.destroy(child);
            child.* = try parseAt(allocator, desc.child.?, json, depth + 1);
            return .{ .optional = child };
        },
        .array => {
            if (json != .array) return error.TypeMismatch;
            const items = try allocator.alloc(ReflectValue, json.array.items.len);
            var built: usize = 0;
            errdefer {
                for (items[0..built]) |*item| item.deinit(allocator);
                allocator.free(items);
            }
            for (json.array.items) |item| {
                items[built] = try parseAt(allocator, desc.child.?, item, depth + 1);
                built += 1;
            }
            return .{ .array = items };
        },
        .structure => {
            if (json != .object) return error.TypeMismatch;
            const fields = try allocator.alloc(ReflectValue.ObjectField, json.object.count());
            var built: usize = 0;
            errdefer {
                for (fields[0..built]) |*field| {
                    allocator.free(field.name);
                    field.value.deinit(allocator);
                }
                allocator.free(fields);
            }
            for (json.object.keys(), json.object.values()) |name, value| {
                const field = for (desc.fields) |*candidate| {
                    if (std.mem.eql(u8, candidate.name, name)) break candidate;
                } else return error.UnknownField;
                const name_copy = try allocator.dupe(u8, name);
                errdefer allocator.free(name_copy);
                fields[built] = .{ .name = name_copy, .value = try parseAt(allocator, field.type_desc, value, depth + 1) };
                built += 1;
            }
            return .{ .object = fields };
        },
        .tagged_union => {
            const name = switch (json) {
                .string => |text| text,
                .object => |object| if (object.count() == 1) object.keys()[0] else return error.TypeMismatch,
                else => return error.TypeMismatch,
            };
            const variant = for (desc.variants) |*candidate| {
                if (std.mem.eql(u8, candidate.name, name)) break candidate;
            } else return error.UnknownVariant;
            const payload: std.json.Value = if (json == .object) json.object.values()[0] else .null;
            const tag = try allocator.dupe(u8, name);
            errdefer allocator.free(tag);
            const type_desc = variant.type_desc orelse {
                if (payload != .null) return error.TypeMismatch;
                return .{ .tagged = .{ .tag = tag, .value = null } };
            };
            const child = try allocator.create(ReflectValue);
            errdefer allocator.destroy(child);
            child.* = try parseAt(allocator, type_desc, payload, depth + 1);
            return .{ .tagged = .{ .tag = tag, .value = child } };
        },
        .custom => return parseUntyped(allocator, json, depth),
    }
}

/// Adapters choose their own representation, so their JSON is passed on by shape. The adapter validates it.
fn parseUntyped(allocator: std.mem.Allocator, json: std.json.Value, depth: u32) ParseError!ReflectValue {
    if (depth > native.max_depth) return error.DepthExceeded;
    switch (json) {
        .null => return .null,
        .bool => |v| return .{ .boolean = v },
        .integer => |v| return .{ .signed = v },
        .float => |v| return .{ .float = v },
        .number_string => |text| return .{ .unsigned = std.fmt.parseInt(u64, text, 10) catch return error.TypeMismatch },
        .string => |v| return .{ .string = try allocator.dupe(u8, v) },
        .array => |list| {
            const items = try allocator.alloc(ReflectValue, list.items.len);
            var built: usize = 0;
            errdefer {
                for (items[0..built]) |*item| item.deinit(allocator);
                allocator.free(items);
            }
            for (list.items) |item| {
                items[built] = try parseUntyped(allocator, item, depth + 1);
                built += 1;
            }
            return .{ .array = items };
        },
        .object => |object| {
            const fields = try allocator.alloc(ReflectValue.ObjectField, object.count());
            var built: usize = 0;
            errdefer {
                for (fields[0..built]) |*field| {
                    allocator.free(field.name);
                    field.value.deinit(allocator);
                }
                allocator.free(fields);
            }
            for (object.keys(), object.values()) |name, value| {
                const name_copy = try allocator.dupe(u8, name);
                errdefer allocator.free(name_copy);
                fields[built] = .{ .name = name_copy, .value = try parseUntyped(allocator, value, depth + 1) };
                built += 1;
            }
            return .{ .object = fields };
        },
    }
}
