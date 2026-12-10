//! Asset Processing & Cooking (`src/assets/processor.zig`).
//!
//! Provides:
//! - `AssetProcessorVTable` & `AssetProcessorDescriptor`: post-import / cook-time asset transforms.
//! - `ProcessorRegistry`: priority-resolved processor lookup with per-owner cleanup.
//! - `CookedAsset`: deterministic `"ZAST"` binary container with CRC-32 integrity check.

const std = @import("std");
const types = @import("types.zig");

pub const AssetArtifact = types.AssetArtifact;

/// Virtual table implemented by asset processors (e.g. compression, mesh optimization).
pub const AssetProcessorVTable = struct {
    process: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, kind: []const u8, input_bytes: []const u8) anyerror!AssetArtifact,
};

/// Registration descriptor for a kind-matched asset processor.
pub const AssetProcessorDescriptor = struct {
    id: []const u8,
    target_kind: []const u8,
    priority: u32 = 100,
    version: u32 = 1,
    owner_id: u64 = 0,
    vtable: *const AssetProcessorVTable,
    context: ?*anyopaque = null,
};

/// Typed serialization/deserialization codec for cooking and loading typed assets.
pub const AssetCodec = struct {
    id: []const u8 = "",
    type_id: u64,
    type_name: []const u8 = "",
    kind: []const u8,
    owner_id: u64 = 0,
    encode: *const fn (allocator: std.mem.Allocator, value: *const anyopaque) anyerror![]u8,
    decode: *const fn (allocator: std.mem.Allocator, bytes: []const u8) anyerror!*anyopaque,
    destroy: *const fn (allocator: std.mem.Allocator, value: *anyopaque) void,
};

/// Registry of `AssetCodec` entries with kind/type lookup and per-owner cleanup.
pub const CodecRegistry = struct {
    allocator: std.mem.Allocator,
    codecs: std.ArrayList(AssetCodec) = .empty,

    pub fn init(allocator: std.mem.Allocator) CodecRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CodecRegistry) void {
        for (self.codecs.items) |c| {
            self.allocator.free(c.id);
            self.allocator.free(c.type_name);
            self.allocator.free(c.kind);
        }
        self.codecs.deinit(self.allocator);
    }

    /// Registers a codec for `kind` and `type_id`.
    pub fn registerCodec(self: *CodecRegistry, desc: AssetCodec) !void {
        const id_copy = try self.allocator.dupe(u8, desc.id);
        errdefer self.allocator.free(id_copy);
        const type_name_copy = try self.allocator.dupe(u8, desc.type_name);
        errdefer self.allocator.free(type_name_copy);
        const kind_copy = try self.allocator.dupe(u8, desc.kind);
        errdefer self.allocator.free(kind_copy);

        try self.codecs.append(self.allocator, .{
            .id = id_copy,
            .type_id = desc.type_id,
            .type_name = type_name_copy,
            .kind = kind_copy,
            .owner_id = desc.owner_id,
            .encode = desc.encode,
            .decode = desc.decode,
            .destroy = desc.destroy,
        });
    }

    /// Unregisters all codecs owned by `owner_id`.
    pub fn unregisterCodecsByOwner(self: *CodecRegistry, owner_id: u64) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.codecs.items.len) {
            if (self.codecs.items[i].owner_id == owner_id) {
                const c = self.codecs.orderedRemove(i);
                self.allocator.free(c.id);
                self.allocator.free(c.type_name);
                self.allocator.free(c.kind);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    /// Resolves a codec matching `kind`.
    pub fn resolveCodecByKind(self: *const CodecRegistry, kind: []const u8) ?AssetCodec {
        for (self.codecs.items) |c| {
            if (std.mem.eql(u8, c.kind, kind)) return c;
        }
        return null;
    }

    /// Resolves a codec matching `type_id` (and optionally `kind` if non-empty).
    pub fn resolveCodecByType(self: *const CodecRegistry, type_id: u64, kind: []const u8) ?AssetCodec {
        for (self.codecs.items) |c| {
            if (c.type_id == type_id and (kind.len == 0 or std.mem.eql(u8, c.kind, kind))) return c;
        }
        for (self.codecs.items) |c| {
            if (c.type_id == type_id) return c;
        }
        return null;
    }
};

/// Registry of `AssetProcessorDescriptor` entries with priority resolution and per-owner cleanup.
pub const ProcessorRegistry = struct {
    allocator: std.mem.Allocator,
    processors: std.ArrayList(AssetProcessorDescriptor) = .empty,

    pub fn init(allocator: std.mem.Allocator) ProcessorRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ProcessorRegistry) void {
        for (self.processors.items) |proc| {
            self.allocator.free(proc.id);
            self.allocator.free(proc.target_kind);
        }
        self.processors.deinit(self.allocator);
    }

    /// Registers a processor for `target_kind`.
    pub fn registerProcessor(self: *ProcessorRegistry, desc: AssetProcessorDescriptor) !void {
        const id_copy = try self.allocator.dupe(u8, desc.id);
        errdefer self.allocator.free(id_copy);
        const kind_copy = try self.allocator.dupe(u8, desc.target_kind);
        errdefer self.allocator.free(kind_copy);

        try self.processors.append(self.allocator, .{
            .id = id_copy,
            .target_kind = kind_copy,
            .priority = desc.priority,
            .version = desc.version,
            .owner_id = desc.owner_id,
            .vtable = desc.vtable,
            .context = desc.context,
        });
    }

    /// Unregisters all processors owned by `owner_id`.
    pub fn unregisterProcessorsByOwner(self: *ProcessorRegistry, owner_id: u64) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.processors.items.len) {
            if (self.processors.items[i].owner_id == owner_id) {
                const proc = self.processors.orderedRemove(i);
                self.allocator.free(proc.id);
                self.allocator.free(proc.target_kind);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    /// Resolves the highest-priority processor matching `kind`.
    pub fn resolveProcessor(self: *const ProcessorRegistry, kind: []const u8) ?AssetProcessorDescriptor {
        var best: ?AssetProcessorDescriptor = null;
        for (self.processors.items) |proc| {
            if (std.mem.eql(u8, proc.target_kind, kind)) {
                if (best == null or proc.priority > best.?.priority) {
                    best = proc;
                }
            }
        }
        return best;
    }
};

/// Binary cooked asset container (`"ZAST"` magic, format version 3, trailing CRC-32).
///
/// Version 3 added `cache_key` to the header: the cook cache key of the asset (see `cook.cacheKey`) at the time it was
/// cooked. A loader that knows the key of the current inputs compares it with the header and rejects a stale file.
/// A zero key means the file was cooked without one (`cook`, `cookWithMeta`). A checked load compares it like any other
/// key, so it is refused unless the expected key is zero too.
pub const CookedAsset = struct {
    pub const magic: [4]u8 = .{ 'Z', 'A', 'S', 'T' };
    /// Current layout. Files of an older version are not read; re-cook them from source.
    pub const format_version: u32 = 3;
    /// Bytes before the kind: magic, version, content hash, processor version, settings hash and cache key.
    const header_bytes: usize = 4 + 4 + 8 + 4 + 8 + 8;

    kind: []u8,
    content_hash: u64,
    processor_version: u32 = 1,
    settings_hash: u64 = 0,
    /// Cook cache key recorded when the file was cooked, or `0` when it has none.
    cache_key: u64 = 0,
    dependencies: [][]u8,
    payload: []u8,

    /// Releases all buffers owned by this `CookedAsset`.
    pub fn deinit(self: *CookedAsset, allocator: std.mem.Allocator) void {
        allocator.free(self.kind);
        for (self.dependencies) |dep| allocator.free(dep);
        allocator.free(self.dependencies);
        allocator.free(self.payload);
        self.* = undefined;
    }

    /// Serializes an asset into the `"ZAST"` binary format with default metadata.
    pub fn cook(
        allocator: std.mem.Allocator,
        kind: []const u8,
        content_hash: u64,
        dependencies: []const []const u8,
        payload: []const u8,
    ) ![]u8 {
        return cookWithMeta(allocator, kind, content_hash, 1, 0, dependencies, payload);
    }

    /// Serializes an asset into the `"ZAST"` binary format with `processor_version`,
    /// `settings_hash`, no cache key (zero), and a trailing CRC-32 checksum.
    pub fn cookWithMeta(
        allocator: std.mem.Allocator,
        kind: []const u8,
        content_hash: u64,
        processor_version: u32,
        settings_hash: u64,
        dependencies: []const []const u8,
        payload: []const u8,
    ) ![]u8 {
        return cookKeyed(allocator, kind, .{
            .content_hash = content_hash,
            .processor_version = processor_version,
            .settings_hash = settings_hash,
        }, dependencies, payload);
    }

    /// Header fields of a cooked file, as `cookKeyed` writes them. `cache_key` is the cook cache key of the inputs
    /// that produced the payload, or `0` for none.
    pub const Meta = struct {
        content_hash: u64,
        processor_version: u32 = 1,
        settings_hash: u64 = 0,
        cache_key: u64 = 0,
    };

    /// Serializes an asset into the `"ZAST"` binary format with the header of `meta`, the dependency URIs or paths in
    /// `dependencies` (in order), and a trailing CRC-32 checksum. Errors: `CookedAssetTooLarge`, `OutOfMemory`.
    pub fn cookKeyed(
        allocator: std.mem.Allocator,
        kind: []const u8,
        meta: Meta,
        dependencies: []const []const u8,
        payload: []const u8,
    ) ![]u8 {
        if (kind.len > std.math.maxInt(u32) or
            dependencies.len > std.math.maxInt(u32) or
            payload.len > std.math.maxInt(u32))
        {
            return error.CookedAssetTooLarge;
        }

        var total_len: usize = header_bytes + 4 + kind.len + 4 + 4 + payload.len + 4;
        for (dependencies) |dep| {
            if (dep.len > std.math.maxInt(u32)) return error.CookedAssetTooLarge;
            total_len += 4 + dep.len;
        }

        const out = try allocator.alloc(u8, total_len);
        errdefer allocator.free(out);

        var cursor: usize = 0;

        // Magic
        @memcpy(out[cursor .. cursor + 4], &magic);
        cursor += 4;

        // Version
        std.mem.writeInt(u32, out[cursor..][0..4], format_version, .little);
        cursor += 4;

        // Content hash
        std.mem.writeInt(u64, out[cursor..][0..8], meta.content_hash, .little);
        cursor += 8;

        // Processor version
        std.mem.writeInt(u32, out[cursor..][0..4], meta.processor_version, .little);
        cursor += 4;

        // Settings hash
        std.mem.writeInt(u64, out[cursor..][0..8], meta.settings_hash, .little);
        cursor += 8;

        // Cook cache key
        std.mem.writeInt(u64, out[cursor..][0..8], meta.cache_key, .little);
        cursor += 8;

        // Kind
        std.mem.writeInt(u32, out[cursor..][0..4], @intCast(kind.len), .little);
        cursor += 4;
        @memcpy(out[cursor .. cursor + kind.len], kind);
        cursor += kind.len;

        // Dependencies
        std.mem.writeInt(u32, out[cursor..][0..4], @intCast(dependencies.len), .little);
        cursor += 4;
        for (dependencies) |dep| {
            std.mem.writeInt(u32, out[cursor..][0..4], @intCast(dep.len), .little);
            cursor += 4;
            @memcpy(out[cursor .. cursor + dep.len], dep);
            cursor += dep.len;
        }

        // Payload
        std.mem.writeInt(u32, out[cursor..][0..4], @intCast(payload.len), .little);
        cursor += 4;
        @memcpy(out[cursor .. cursor + payload.len], payload);
        cursor += payload.len;

        // Trailing CRC-32 over all preceding bytes
        const crc = std.hash.Crc32.hash(out[0..cursor]);
        std.mem.writeInt(u32, out[cursor..][0..4], crc, .little);
        cursor += 4;

        std.debug.assert(cursor == total_len);
        return out;
    }

    /// Validates and deserializes a `"ZAST"` binary buffer into an owned `CookedAsset`.
    /// Errors: `CookedFormatTooOld` for a version below `format_version` (re-cook from source; the layout of an
    /// older file is not read), `UnsupportedCookedVersion` for a newer one, and `CookedAssetCorrupted` on a CRC-32
    /// mismatch. A format change must bump `format_version`; the cook writer never replaces a published file with
    /// different bytes unless asked (see `cook.commitPublish`).
    pub fn loadCooked(allocator: std.mem.Allocator, bytes: []const u8) !CookedAsset {
        // Minimum: header(header_bytes) + kind_len(4) + dep_count(4) + payload_len(4) + crc(4)
        if (bytes.len < header_bytes + 16) return error.InvalidCookedAsset;
        if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.InvalidCookedMagic;

        const version = std.mem.readInt(u32, bytes[4..8], .little);
        if (version < format_version) return error.CookedFormatTooOld;
        if (version != format_version) return error.UnsupportedCookedVersion;

        const data_end = bytes.len - 4;
        const expected_crc = std.mem.readInt(u32, bytes[data_end..][0..4], .little);
        const actual_crc = std.hash.Crc32.hash(bytes[0..data_end]);
        if (expected_crc != actual_crc) return error.CookedAssetCorrupted;

        var cursor: usize = 8;
        const content_hash = std.mem.readInt(u64, bytes[cursor..][0..8], .little);
        cursor += 8;

        const processor_version = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
        cursor += 4;

        const settings_hash = std.mem.readInt(u64, bytes[cursor..][0..8], .little);
        cursor += 8;

        const cache_key = std.mem.readInt(u64, bytes[cursor..][0..8], .little);
        cursor += 8;

        if (cursor + 4 > data_end) return error.InvalidCookedAsset;
        const kind_len = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
        cursor += 4;
        if (cursor + kind_len > data_end) return error.InvalidCookedAsset;
        const kind = try allocator.dupe(u8, bytes[cursor .. cursor + kind_len]);
        errdefer allocator.free(kind);
        cursor += kind_len;

        if (cursor + 4 > data_end) return error.InvalidCookedAsset;
        const dep_count = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
        cursor += 4;

        // Sanity check remaining bytes can at least hold dep_count length prefixes
        if (dep_count > (data_end - cursor) / 4) return error.InvalidCookedAsset;

        var deps = try allocator.alloc([]u8, dep_count);
        var initialized_deps: usize = 0;
        errdefer {
            for (deps[0..initialized_deps]) |d| allocator.free(d);
            allocator.free(deps);
        }

        for (0..dep_count) |i| {
            if (cursor + 4 > data_end) return error.InvalidCookedAsset;
            const dep_len = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
            cursor += 4;
            if (cursor + dep_len > data_end) return error.InvalidCookedAsset;
            deps[i] = try allocator.dupe(u8, bytes[cursor .. cursor + dep_len]);
            initialized_deps += 1;
            cursor += dep_len;
        }

        if (cursor + 4 > data_end) return error.InvalidCookedAsset;
        const payload_len = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
        cursor += 4;
        if (cursor + payload_len != data_end) return error.InvalidCookedAsset;
        const payload = try allocator.dupe(u8, bytes[cursor .. cursor + payload_len]);
        errdefer allocator.free(payload);

        return .{
            .kind = kind,
            .content_hash = content_hash,
            .processor_version = processor_version,
            .settings_hash = settings_hash,
            .cache_key = cache_key,
            .dependencies = deps,
            .payload = payload,
        };
    }
};
