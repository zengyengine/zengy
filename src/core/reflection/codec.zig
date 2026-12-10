//! Versioned binary codec for native reflected values (`core/reflection/codec`).
//!
//! Envelope layout (all integers little endian):
//! `magic "ZRFL"` | `u16 format` | `u16 reserved (0)` | `u128 stable type id` |
//! `u32 schema version` | `u32 payload length` | `u32 CRC-32 of payload` | payload.
//!
//! The payload encodes a recursive `ReflectValue` with one tag byte per node. Object fields keep
//! declaration order, so encoding is deterministic. Enums and tagged unions are stored by name,
//! which keeps data stable when declarations are reordered.
//!
//! Decoding checks the envelope, the type identity, the schema version and the CRC before reading
//! the payload. Every length is validated against the remaining input and against `Limits` before
//! any allocation, so hostile input can fail but cannot force a large allocation.
//!
//! Envelopes from an older schema version are upgraded only through explicit `Migration` steps
//! (`decodeMigrated`). `decodeTyped` reports any version mismatch instead of guessing.

const std = @import("std");
const native = @import("native.zig");
const core_reflection = @import("../reflection.zig");

const ReflectValue = core_reflection.ReflectValue;

/// Four-byte envelope magic.
pub const magic = "ZRFL";
/// Envelope format version understood by this build. Changing the layout bumps this value.
pub const format_version: u16 = 1;
/// Size in bytes of the fixed envelope header.
pub const header_size: usize = 36;

const tag_null: u8 = 0;
const tag_boolean: u8 = 1;
const tag_signed: u8 = 2;
const tag_unsigned: u8 = 3;
const tag_float: u8 = 4;
const tag_string: u8 = 5;
const tag_array: u8 = 6;
const tag_object: u8 = 7;
const tag_none: u8 = 8;
const tag_some: u8 = 9;
const tag_tagged: u8 = 10;

/// Limits applied while encoding and decoding. Exceeding a limit is an error, never a truncation.
pub const Limits = struct {
    /// Maximum nesting depth of values.
    max_depth: u32 = native.max_depth,
    /// Maximum payload size in bytes, excluding the envelope header.
    max_payload_bytes: usize = 16 * 1024 * 1024,
    /// Maximum length in bytes of a string, object key or variant name.
    max_string_bytes: usize = 1024 * 1024,
    /// Maximum number of elements in one array or object.
    max_elements: usize = 65_536,
};

/// Errors that encoding can report.
pub const EncodeError = native.ToValueError || error{ LimitExceeded, PayloadTooLarge };

/// Errors that decoding can report before the value is converted to its native type.
pub const DecodeError = std.mem.Allocator.Error || error{
    Truncated,
    BadMagic,
    UnsupportedFormat,
    TypeIdMismatch,
    SchemaVersionMismatch,
    ChecksumMismatch,
    UnknownTag,
    InvalidValue,
    LimitExceeded,
    DepthExceeded,
    TrailingData,
};

const Writer = struct {
    allocator: std.mem.Allocator,
    bytes: *std.ArrayList(u8),
    limits: Limits,

    fn byte(self: *Writer, value: u8) !void {
        try self.bytes.append(self.allocator, value);
    }

    fn u32le(self: *Writer, value: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, value, .little);
        try self.bytes.appendSlice(self.allocator, &buf);
    }

    fn u64le(self: *Writer, value: u64) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, value, .little);
        try self.bytes.appendSlice(self.allocator, &buf);
    }

    fn sized(self: *Writer, text: []const u8) EncodeError!void {
        if (text.len > self.limits.max_string_bytes) return error.LimitExceeded;
        try self.u32le(@intCast(text.len));
        try self.bytes.appendSlice(self.allocator, text);
    }
};

fn encodeValue(w: *Writer, value: *const ReflectValue, depth: u32) EncodeError!void {
    if (depth > w.limits.max_depth) return error.DepthExceeded;
    switch (value.*) {
        .null => try w.byte(tag_null),
        .boolean => |b| {
            try w.byte(tag_boolean);
            try w.byte(if (b) 1 else 0);
        },
        .signed => |v| {
            try w.byte(tag_signed);
            try w.u64le(@bitCast(v));
        },
        .unsigned => |v| {
            try w.byte(tag_unsigned);
            try w.u64le(v);
        },
        .float => |v| {
            try w.byte(tag_float);
            try w.u64le(@bitCast(v));
        },
        .string => |text| {
            try w.byte(tag_string);
            try w.sized(text);
        },
        .array => |items| {
            if (items.len > w.limits.max_elements) return error.LimitExceeded;
            try w.byte(tag_array);
            try w.u32le(@intCast(items.len));
            for (items) |*item| try encodeValue(w, item, depth + 1);
        },
        .object => |fields| {
            if (fields.len > w.limits.max_elements) return error.LimitExceeded;
            try w.byte(tag_object);
            try w.u32le(@intCast(fields.len));
            for (fields) |*field| {
                try w.sized(field.name);
                try encodeValue(w, &field.value, depth + 1);
            }
        },
        .optional => |maybe| {
            if (maybe) |child| {
                try w.byte(tag_some);
                try encodeValue(w, child, depth + 1);
            } else {
                try w.byte(tag_none);
            }
        },
        .tagged => |tagged| {
            try w.byte(tag_tagged);
            try w.sized(tagged.tag);
            if (tagged.value) |child| {
                try w.byte(1);
                try encodeValue(w, child, depth + 1);
            } else {
                try w.byte(0);
            }
        },
    }
}

const Reader = struct {
    allocator: std.mem.Allocator,
    bytes: []const u8,
    pos: usize = 0,
    limits: Limits,

    fn take(self: *Reader, len: usize) DecodeError![]const u8 {
        if (len > self.bytes.len - self.pos) return error.Truncated;
        const slice = self.bytes[self.pos .. self.pos + len];
        self.pos += len;
        return slice;
    }

    fn byte(self: *Reader) DecodeError!u8 {
        return (try self.take(1))[0];
    }

    fn u32le(self: *Reader) DecodeError!u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    fn u64le(self: *Reader) DecodeError!u64 {
        return std.mem.readInt(u64, (try self.take(8))[0..8], .little);
    }

    /// Reads a count of elements and rejects it when it cannot fit the remaining input, since every
    /// element occupies at least one byte.
    fn elementCount(self: *Reader) DecodeError!usize {
        const n: usize = try self.u32le();
        if (n > self.limits.max_elements) return error.LimitExceeded;
        if (n > self.bytes.len - self.pos) return error.Truncated;
        return n;
    }

    fn sized(self: *Reader) DecodeError![]const u8 {
        const n: usize = try self.u32le();
        if (n > self.limits.max_string_bytes) return error.LimitExceeded;
        return self.take(n);
    }
};

fn decodeValue(r: *Reader, depth: u32) DecodeError!ReflectValue {
    if (depth > r.limits.max_depth) return error.DepthExceeded;
    const tag = try r.byte();
    switch (tag) {
        tag_null => return .null,
        tag_boolean => return .{ .boolean = switch (try r.byte()) {
            0 => false,
            1 => true,
            else => return error.InvalidValue,
        } },
        tag_signed => return .{ .signed = @bitCast(try r.u64le()) },
        tag_unsigned => return .{ .unsigned = try r.u64le() },
        tag_float => {
            const value: f64 = @bitCast(try r.u64le());
            if (!std.math.isFinite(value)) return error.InvalidValue;
            return .{ .float = value };
        },
        tag_string => {
            const copy = try r.allocator.dupe(u8, try r.sized());
            return .{ .string = copy };
        },
        tag_array => {
            const n = try r.elementCount();
            const items = try r.allocator.alloc(ReflectValue, n);
            var built: usize = 0;
            errdefer {
                for (items[0..built]) |*item| item.deinit(r.allocator);
                r.allocator.free(items);
            }
            while (built < n) : (built += 1) items[built] = try decodeValue(r, depth + 1);
            return .{ .array = items };
        },
        tag_object => {
            const n = try r.elementCount();
            const fields = try r.allocator.alloc(ReflectValue.ObjectField, n);
            var built: usize = 0;
            errdefer {
                for (fields[0..built]) |*field| {
                    r.allocator.free(field.name);
                    field.value.deinit(r.allocator);
                }
                r.allocator.free(fields);
            }
            while (built < n) : (built += 1) {
                const name = try r.allocator.dupe(u8, try r.sized());
                errdefer r.allocator.free(name);
                const value = try decodeValue(r, depth + 1);
                fields[built] = .{ .name = name, .value = value };
            }
            return .{ .object = fields };
        },
        tag_none => return .{ .optional = null },
        tag_some => {
            const ptr = try r.allocator.create(ReflectValue);
            errdefer r.allocator.destroy(ptr);
            ptr.* = try decodeValue(r, depth + 1);
            return .{ .optional = ptr };
        },
        tag_tagged => {
            const name = try r.allocator.dupe(u8, try r.sized());
            errdefer r.allocator.free(name);
            switch (try r.byte()) {
                0 => return .{ .tagged = .{ .tag = name, .value = null } },
                1 => {
                    const ptr = try r.allocator.create(ReflectValue);
                    errdefer r.allocator.destroy(ptr);
                    ptr.* = try decodeValue(r, depth + 1);
                    return .{ .tagged = .{ .tag = name, .value = ptr } };
                },
                else => return error.InvalidValue,
            }
        },
        else => return error.UnknownTag,
    }
}

/// Encodes a native value of type `T` into a checksummed envelope owned by the caller. Fields that are
/// transient or declare `serialize = false` are not written; decoding restores them to their defaults.
pub fn encodeTyped(
    comptime T: type,
    allocator: std.mem.Allocator,
    value: T,
    limits: Limits,
) ![]u8 {
    const identity = comptime native.identityOf(T);

    // Transient and non-serialized fields are left out, so decoding restores their defaults.
    var tree = try native.toPersistedValue(T, allocator, value);
    defer tree.deinit(allocator);

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    var pw = Writer{ .allocator = allocator, .bytes = &payload, .limits = limits };
    try encodeValue(&pw, &tree, 0);
    if (payload.items.len > limits.max_payload_bytes) return error.PayloadTooLarge;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, magic);
    var header: [header_size - magic.len]u8 = undefined;
    std.mem.writeInt(u16, header[0..2], format_version, .little);
    std.mem.writeInt(u16, header[2..4], 0, .little);
    std.mem.writeInt(u128, header[4..20], identity.stable_id, .little);
    std.mem.writeInt(u32, header[20..24], identity.version, .little);
    std.mem.writeInt(u32, header[24..28], @intCast(payload.items.len), .little);
    std.mem.writeInt(u32, header[28..32], std.hash.Crc32.hash(payload.items), .little);
    try out.appendSlice(allocator, &header);
    try out.appendSlice(allocator, payload.items);
    return out.toOwnedSlice(allocator);
}

/// Decodes an envelope produced by `encodeTyped` and converts it to `T`.
///
/// Fails when the envelope is malformed, the type identity or schema version does not match, the
/// checksum is wrong, a limit is exceeded, or the decoded value violates a declared bound. Any
/// version other than the current one is reported; use `decodeMigrated` to upgrade older data.
pub fn decodeTyped(
    comptime T: type,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    limits: Limits,
) !T {
    const identity = comptime native.identityOf(T);
    const envelope = try parseEnvelope(bytes, identity, limits, false);
    const payload = envelope.payload;

    var reader = Reader{ .allocator = allocator, .bytes = payload, .limits = limits };
    var tree = try decodeValue(&reader, 0);
    defer tree.deinit(allocator);
    if (reader.pos != payload.len) return error.TrailingData;

    const value = try native.fromValue(T, &tree);
    try native.validate(T, &value);
    return value;
}

/// Decodes an envelope written by this type at any version up to its current one, upgrading it
/// with `migrations`. A stored version `v` below the current version needs a step whose
/// `from_version` is `v`. Steps run in ascending order, and the first matching step is used.
///
/// Fails with `MissingMigration` when a needed step is absent and with `SchemaVersionMismatch` when
/// the envelope is newer than this build. Other failures match `decodeTyped`, and the migration
/// steps run on a private copy, so the input bytes and the caller's values are unchanged on error.
/// Steps are not bounded by `Limits` beyond the decoded payload, so each step must enforce its own.
pub fn decodeMigrated(
    comptime T: type,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    limits: Limits,
    migrations: []const Migration,
) !T {
    const identity = comptime native.identityOf(T);
    const envelope = try parseEnvelope(bytes, identity, limits, true);

    var reader = Reader{ .allocator = allocator, .bytes = envelope.payload, .limits = limits };
    var tree = try decodeValue(&reader, 0);
    defer tree.deinit(allocator);
    if (reader.pos != envelope.payload.len) return error.TrailingData;

    var version = envelope.version;
    while (version < identity.version) : (version += 1) {
        const step = findMigration(migrations, version) orelse return error.MissingMigration;
        try step.migrate(allocator, &tree);
    }

    const value = try native.fromValue(T, &tree);
    try native.validate(T, &value);
    return value;
}

fn findMigration(migrations: []const Migration, from_version: u32) ?Migration {
    for (migrations) |step| {
        if (step.from_version == from_version) return step;
    }
    return null;
}

/// Errors that a migration step can report, including those of `appendField`.
pub const MigrationError = std.mem.Allocator.Error || error{MigrationFailed};

/// One upgrade step over a decoded value tree. `migrate` turns a value stored at `from_version`
/// into the shape of `from_version + 1`. On error the value must still be accepted by
/// `ReflectValue.deinit`, because the decoder discards it.
pub const Migration = struct {
    from_version: u32,
    migrate: *const fn (allocator: std.mem.Allocator, value: *ReflectValue) MigrationError!void,
};

/// Appends `value` as a field named `name` to the object at `object`, for migrations that introduce
/// a field. Ownership of `value` transfers on success and on failure. Fails with `MigrationFailed`
/// when `object` is not an object or already has a field called `name`.
pub fn appendField(
    allocator: std.mem.Allocator,
    object: *ReflectValue,
    name: []const u8,
    value: ReflectValue,
) MigrationError!void {
    var owned = value;
    errdefer owned.deinit(allocator);
    const old = switch (object.*) {
        .object => |fields| fields,
        else => return error.MigrationFailed,
    };
    for (old) |field| {
        if (std.mem.eql(u8, field.name, name)) return error.MigrationFailed;
    }

    const grown = try allocator.alloc(ReflectValue.ObjectField, old.len + 1);
    errdefer allocator.free(grown);
    const name_copy = try allocator.dupe(u8, name);
    @memcpy(grown[0..old.len], old);
    grown[old.len] = .{ .name = name_copy, .value = owned };
    allocator.free(old);
    object.* = .{ .object = grown };
}

const Envelope = struct { version: u32, payload: []const u8 };

/// Checks the envelope header, payload length and checksum, and returns the stored version with the
/// payload. A version newer than `identity.version` is always rejected; an older one is accepted only
/// when `allow_older` is set.
fn parseEnvelope(bytes: []const u8, identity: native.Identity, limits: Limits, allow_older: bool) DecodeError!Envelope {
    if (bytes.len < header_size) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.BadMagic;
    if (std.mem.readInt(u16, bytes[4..6], .little) != format_version) return error.UnsupportedFormat;
    if (std.mem.readInt(u16, bytes[6..8], .little) != 0) return error.UnsupportedFormat;
    if (std.mem.readInt(u128, bytes[8..24], .little) != identity.stable_id) return error.TypeIdMismatch;
    const version = std.mem.readInt(u32, bytes[24..28], .little);
    if (version > identity.version or (!allow_older and version != identity.version)) return error.SchemaVersionMismatch;

    const payload_len: usize = std.mem.readInt(u32, bytes[28..32], .little);
    if (payload_len > limits.max_payload_bytes) return error.LimitExceeded;
    const payload = bytes[header_size..];
    if (payload.len < payload_len) return error.Truncated;
    if (payload.len > payload_len) return error.TrailingData;

    const crc = std.mem.readInt(u32, bytes[32..36], .little);
    if (std.hash.Crc32.hash(payload) != crc) return error.ChecksumMismatch;
    return .{ .version = version, .payload = payload };
}
