//! Save-game slots, atomic generations, settings, region snapshots, and worker serialization.

const std = @import("std");
const engine = @import("engine");

/// Typed window, audio and layout preferences to store through `Store.saveSettings`.
pub const user_settings = @import("user_settings.zig");

/// Stable 128-bit identifier for content, regions, resource codecs, and spawned instances.
pub const StableId = u128;

/// Builds a deterministic 128-bit content ID from authored namespace and name strings.
pub fn stableId(namespace: []const u8, name: []const u8) StableId {
    const high = std.hash.Wyhash.hash(0x243f6a8885a308d3, namespace);
    const low = std.hash.Wyhash.hash(high ^ 0x13198a2e03707344, name);
    return (@as(StableId, high) << 64) | low;
}

/// Current on-disk format. Older formats are rejected; this module does not provide compatibility fallbacks.
pub const format_version: u32 = 1;
/// Maximum default size of one encoded save or settings file.
pub const default_max_file_bytes: usize = 256 * 1024 * 1024;
const save_magic = "ZENGYSAV";
const manifest_magic = "ZENGYIDX";
const settings_magic = "ZENGYSET";
const checksum_size = @sizeOf(u64);
const checksum_seed: u64 = 0x6a09e667f3bcc909;
const max_slot_name_bytes = 64;
const max_game_version_bytes = 256;
const max_sections = 100_000;
var save_publication_mutex: std.Io.Mutex = .init;

/// Describes one content object removed from its authored defaults.
pub const Tombstone = struct {
    content_id: StableId,
    instance_id: StableId = 0,
};

/// Describes one runtime-spawned object whose authored content is identified by stable IDs.
pub const SpawnedEntity = struct {
    instance_id: StableId,
    content_id: StableId,
    payload: []const u8,
};

/// Opaque resource state captured by an owner-registered serializer.
pub const ResourceSection = struct {
    id: StableId,
    schema_version: u32,
    required: bool = true,
    payload: []const u8,
};

/// Releases the payload buffers and section slice returned by `ResourceCodecRegistry.capture`.
pub fn freeResourceSections(allocator: std.mem.Allocator, sections: []ResourceSection) void {
    for (sections) |section| allocator.free(@constCast(section.payload));
    allocator.free(sections);
}

/// Region-owned changes that remain serializable while the region is not resident in the ECS.
pub const RegionSnapshot = struct {
    id: StableId,
    schema_version: u32 = 1,
    payload: []const u8,
    tombstones: []const Tombstone = &.{},
    spawned_entities: []const SpawnedEntity = &.{},
};

/// Human-readable save metadata stored in the same generation as its payload.
pub const SlotMetadata = struct {
    game_version: []const u8,
    saved_at_unix_ms: u64,
    playtime_ms: u64 = 0,
    schema_version: u32 = 1,
};

/// Immutable game-owned snapshot supplied to `Store.save` at a safe scheduler boundary.
pub const SaveDocument = struct {
    metadata: SlotMetadata,
    world_payload: []const u8,
    resources: []const ResourceSection = &.{},
    regions: []const RegionSnapshot = &.{},
};

/// Limits applied before allocations or file writes.
pub const StoreOptions = struct {
    max_file_bytes: usize = default_max_file_bytes,
};

/// Result returned when a committed save generation is published.
pub const SaveReceipt = struct {
    generation: u64,
    byte_count: usize,
    checksum: u64,
};

/// An owned decoded save generation.
pub const LoadedSave = struct {
    allocator: std.mem.Allocator,
    generation: u64,
    metadata: SlotMetadata,
    game_version_owned: []u8,
    world_payload: []u8,
    resources: []ResourceSection,
    regions: []RegionSnapshot,
    recovered_previous_generation: bool = false,

    /// Releases all strings, blobs, and nested region data allocated by `Store.load`.
    pub fn deinit(self: *LoadedSave) void {
        const allocator = self.allocator;
        allocator.free(self.game_version_owned);
        allocator.free(self.world_payload);
        for (self.resources) |section| allocator.free(@constCast(section.payload));
        allocator.free(self.resources);
        for (self.regions) |region| {
            allocator.free(@constCast(region.payload));
            allocator.free(@constCast(region.tombstones));
            for (region.spawned_entities) |spawned| allocator.free(@constCast(spawned.payload));
            allocator.free(@constCast(region.spawned_entities));
        }
        allocator.free(self.regions);
        self.* = undefined;
    }

    /// Returns a borrowed view of the loaded save as a `SaveDocument`.
    pub fn document(self: *const LoadedSave) SaveDocument {
        return .{
            .metadata = self.metadata,
            .world_payload = self.world_payload,
            .resources = self.resources,
            .regions = self.regions,
        };
    }
};

/// Owned slot metadata entry returned by `Store.list`.
pub const SlotInfo = struct {
    id: []u8,
    generation: u64,
    metadata: SlotMetadata,
    game_version_owned: []u8,
};

/// Owned list of valid slots returned by `Store.list`.
pub const SlotList = struct {
    allocator: std.mem.Allocator,
    items: []SlotInfo,

    /// Releases metadata and slot IDs returned by `Store.list`.
    pub fn deinit(self: *SlotList) void {
        for (self.items) |slot| {
            self.allocator.free(slot.id);
            self.allocator.free(slot.game_version_owned);
        }
        self.allocator.free(self.items);
        self.* = undefined;
    }
};

/// Filesystem-backed save store. Every successful save publishes a new immutable generation.
pub const Store = struct {
    allocator: std.mem.Allocator,
    root_path: []u8,
    options: StoreOptions,

    /// Creates a store rooted at `root_path`; the directory is created by the first write.
    pub fn init(allocator: std.mem.Allocator, root_path: []const u8, options: StoreOptions) !Store {
        if (root_path.len == 0 or options.max_file_bytes < 128) return error.InvalidStoreOptions;
        return .{
            .allocator = allocator,
            .root_path = try allocator.dupe(u8, root_path),
            .options = options,
        };
    }

    /// Releases the copied root path.
    pub fn deinit(self: *Store) void {
        self.allocator.free(self.root_path);
        self.* = undefined;
    }

    /// Creates a slot by publishing its first complete save; an existing slot is left untouched.
    pub fn create(self: *Store, io: std.Io, slot_id: []const u8, document: SaveDocument) !SaveReceipt {
        return self.saveInternal(io, slot_id, document, null, true);
    }

    /// Writes, validates, and atomically publishes a complete save generation.
    pub fn save(self: *Store, io: std.Io, slot_id: []const u8, document: SaveDocument) !SaveReceipt {
        return self.saveInternal(io, slot_id, document, null, false);
    }

    /// Copies a scheduler-boundary snapshot and writes it through the bounded I/O task pool.
    pub fn saveAsync(self: *const Store, pool: *engine.TaskPool, slot_id: []const u8, document: SaveDocument) !AsyncSave {
        try validateSlotId(slot_id);
        _ = try documentEncodedSize(document, self.options.max_file_bytes);
        const context = try SaveJobContext.clone(self.allocator, self, slot_id, document);
        errdefer SaveJobContext.discard(self.allocator, context);
        return .{ .handle = try pool.submitOwned(SaveReceipt, context, runSaveJob, .{ .class = .io }, SaveJobContext.deinit, null) };
    }

    /// Loads the current committed generation, falling back to the previous committed pointer if it is missing or
    /// damaged. `error.OutOfMemory` and `error.Canceled` are returned and never cause a fallback.
    pub fn load(self: *Store, io: std.Io, slot_id: []const u8) !LoadedSave {
        var committed = try self.readCommitted(io, slot_id, loadGeneration);
        committed.value.recovered_previous_generation = committed.recovered_previous;
        return committed.value;
    }

    fn Committed(comptime T: type) type {
        return struct { value: T, recovered_previous: bool };
    }

    fn PayloadOf(comptime Function: type) type {
        return @typeInfo(@typeInfo(Function).@"fn".return_type.?).error_union.payload;
    }

    /// Reads the generation the current manifest names with `read`, or the previous one when that fails.
    fn readCommitted(self: *Store, io: std.Io, slot_id: []const u8, comptime read: anytype) !Committed(PayloadOf(@TypeOf(read))) {
        try validateSlotId(slot_id);
        const current = try self.manifestPath(slot_id, "current.bin");
        defer self.allocator.free(current);
        const previous = try self.manifestPath(slot_id, "previous.bin");
        defer self.allocator.free(previous);

        var had_manifest = false;
        const current_bytes = std.Io.Dir.cwd().readFileAlloc(io, current, self.allocator, .limited(64)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (current_bytes) |bytes| {
            had_manifest = true;
            defer self.allocator.free(bytes);
            const manifest = decodeManifest(bytes) catch null;
            if (manifest) |decoded| {
                if (read(self, io, slot_id, decoded.generation)) |value| {
                    return .{ .value = value, .recovered_previous = false };
                } else |err| try rethrowTransient(err);
            }
        }

        const previous_bytes = std.Io.Dir.cwd().readFileAlloc(io, previous, self.allocator, .limited(64)) catch |err| switch (err) {
            error.FileNotFound => return if (had_manifest) error.SaveSlotCorrupt else error.SaveSlotNotFound,
            else => return err,
        };
        defer self.allocator.free(previous_bytes);
        const manifest = try decodeManifest(previous_bytes);
        return .{ .value = try read(self, io, slot_id, manifest.generation), .recovered_previous = true };
    }

    /// Returns slot metadata for every valid current or recoverable previous generation. Damaged slots are left out.
    /// Fails with `error.OutOfMemory` or `error.Canceled` instead of leaving out a valid slot.
    ///
    /// Only the metadata is decoded and kept. Each file is still read once from end to end, in small chunks, because
    /// its checksum covers all of it, so a damaged payload leaves the slot out. The section layout behind a correct
    /// checksum is not checked here; `load` does that.
    pub fn list(self: *Store, io: std.Io) !SlotList {
        var entries: std.ArrayList(SlotInfo) = .empty;
        errdefer {
            for (entries.items) |slot| {
                self.allocator.free(slot.id);
                self.allocator.free(slot.game_version_owned);
            }
            entries.deinit(self.allocator);
        }

        var root = std.Io.Dir.cwd().openDir(io, self.root_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return .{ .allocator = self.allocator, .items = try entries.toOwnedSlice(self.allocator) },
            else => return err,
        };
        defer root.close(io);
        var iter = root.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .directory or !isValidSlotId(entry.name)) continue;
            const committed = self.readCommitted(io, entry.name, readGenerationMetadata) catch |err| {
                try rethrowTransient(err);
                continue;
            };
            const header = &committed.value;
            const id = try self.allocator.dupe(u8, entry.name);
            errdefer self.allocator.free(id);
            const version = try self.allocator.dupe(u8, header.game_version[0..header.game_version_len]);
            errdefer self.allocator.free(version);
            try entries.append(self.allocator, .{
                .id = id,
                .generation = header.generation,
                .metadata = .{ .game_version = version, .saved_at_unix_ms = header.saved_at_unix_ms, .playtime_ms = header.playtime_ms, .schema_version = header.schema_version },
                .game_version_owned = version,
            });
        }
        return .{ .allocator = self.allocator, .items = try entries.toOwnedSlice(self.allocator) };
    }

    /// Deletes a slot directory. No other slot can be addressed through `slot_id`.
    pub fn delete(self: *Store, io: std.Io, slot_id: []const u8) !void {
        try validateSlotId(slot_id);
        const path = try std.fs.path.join(self.allocator, &.{ self.root_path, slot_id });
        defer self.allocator.free(path);
        try std.Io.Dir.cwd().deleteTree(io, path);
    }

    /// Atomically saves user settings separately from gameplay slots.
    pub fn saveSettings(self: *Store, io: std.Io, bytes: []const u8) !void {
        const encoded = try encodeSettings(self.allocator, bytes, self.options.max_file_bytes);
        defer self.allocator.free(encoded);
        try std.Io.Dir.cwd().createDirPath(io, self.root_path);
        const path = try std.fs.path.join(self.allocator, &.{ self.root_path, "settings.bin" });
        defer self.allocator.free(path);
        try writeAtomic(io, path, encoded);
    }

    /// Loads independently stored user settings; `null` means no settings file exists.
    pub fn loadSettings(self: *Store, io: std.Io) !?[]u8 {
        const path = try std.fs.path.join(self.allocator, &.{ self.root_path, "settings.bin" });
        defer self.allocator.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(self.options.max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer self.allocator.free(bytes);
        return try decodeSettings(self.allocator, bytes);
    }

    /// Exports the current committed generation as a standalone, checksum-validated backup file.
    pub fn exportSlot(self: *Store, io: std.Io, slot_id: []const u8, backup_path: []const u8) !void {
        var loaded = try self.load(io, slot_id);
        defer loaded.deinit();
        const manifest_path = try self.manifestPath(slot_id, if (loaded.recovered_previous_generation) "previous.bin" else "current.bin");
        defer self.allocator.free(manifest_path);
        const manifest_bytes = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, self.allocator, .limited(64));
        defer self.allocator.free(manifest_bytes);
        const manifest = try decodeManifest(manifest_bytes);
        const generation_path = try self.generationPath(slot_id, manifest.generation);
        defer self.allocator.free(generation_path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, generation_path, self.allocator, .limited(self.options.max_file_bytes));
        defer self.allocator.free(bytes);
        var validation = try decodeSave(self.allocator, bytes, self.options.max_file_bytes);
        validation.deinit();
        try writeAtomic(io, backup_path, bytes);
    }

    /// Imports a standalone backup into a slot by validating and publishing it as a new generation.
    pub fn importSlot(self: *Store, io: std.Io, slot_id: []const u8, backup_path: []const u8) !SaveReceipt {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, backup_path, self.allocator, .limited(self.options.max_file_bytes));
        defer self.allocator.free(bytes);
        var loaded = try decodeSave(self.allocator, bytes, self.options.max_file_bytes);
        defer loaded.deinit();
        return self.save(io, slot_id, loaded.document());
    }

    fn saveInternal(self: *Store, io: std.Io, slot_id: []const u8, document: SaveDocument, fail_after: ?PublishStep, require_absent: bool) !SaveReceipt {
        try validateSlotId(slot_id);
        const encoded_size = try documentEncodedSize(document, self.options.max_file_bytes);
        _ = encoded_size;
        save_publication_mutex.lockUncancelable(io);
        defer save_publication_mutex.unlock(io);
        try std.Io.Dir.cwd().createDirPath(io, self.root_path);
        const slot_dir = try std.fs.path.join(self.allocator, &.{ self.root_path, slot_id });
        defer self.allocator.free(slot_dir);
        try std.Io.Dir.cwd().createDirPath(io, slot_dir);

        const current_path = try self.manifestPath(slot_id, "current.bin");
        defer self.allocator.free(current_path);
        const previous_path = try self.manifestPath(slot_id, "previous.bin");
        defer self.allocator.free(previous_path);

        if (require_absent) {
            if (try pathExists(io, current_path)) return error.SlotAlreadyExists;
            if (try pathExists(io, previous_path)) return error.SlotAlreadyExists;
        }

        var previous = try readCommittedManifest(self, io, slot_id, current_path);
        if (previous == null) previous = try readCommittedManifest(self, io, slot_id, previous_path);
        defer if (previous) |*committed| self.allocator.free(committed.bytes);

        const generation = if (previous) |old| std.math.add(u64, old.manifest.generation, 1) catch return error.GenerationExhausted else 1;
        const encoded = try encodeSave(self.allocator, generation, document, self.options.max_file_bytes);
        defer self.allocator.free(encoded);
        var validated = try decodeSave(self.allocator, encoded, self.options.max_file_bytes);
        validated.deinit();

        const generation_path = try self.generationPath(slot_id, generation);
        defer self.allocator.free(generation_path);
        try writeAtomic(io, generation_path, encoded);
        try injectFailpoint(fail_after, .generation_published);

        const disk_copy = try std.Io.Dir.cwd().readFileAlloc(io, generation_path, self.allocator, .limited(self.options.max_file_bytes));
        defer self.allocator.free(disk_copy);
        var verified = try decodeSave(self.allocator, disk_copy, self.options.max_file_bytes);
        verified.deinit();

        if (previous) |old| {
            try writeAtomic(io, previous_path, old.bytes);
            try injectFailpoint(fail_after, .previous_pointer_published);
        }

        const manifest_bytes = try encodeManifest(self.allocator, .{ .generation = generation });
        defer self.allocator.free(manifest_bytes);
        try writeAtomic(io, current_path, manifest_bytes);
        try injectFailpoint(fail_after, .current_pointer_published);
        self.pruneGenerations(io, slot_id, generation, if (previous) |old| old.manifest.generation else null);

        return .{
            .generation = generation,
            .byte_count = encoded.len,
            .checksum = readChecksum(encoded),
        };
    }

    fn loadGeneration(self: *Store, io: std.Io, slot_id: []const u8, generation: u64) !LoadedSave {
        const path = try self.generationPath(slot_id, generation);
        defer self.allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(self.options.max_file_bytes));
        defer self.allocator.free(bytes);
        var loaded = try decodeSave(self.allocator, bytes, self.options.max_file_bytes);
        if (loaded.generation != generation) {
            loaded.deinit();
            return error.GenerationMismatch;
        }
        return loaded;
    }

    /// Reads the metadata of one generation and checks the checksum of the whole file without keeping its payload.
    fn readGenerationMetadata(self: *Store, io: std.Io, slot_id: []const u8, generation: u64) !GenerationMetadata {
        const path = try self.generationPath(slot_id, generation);
        defer self.allocator.free(path);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const size = try file.length(io);
        if (size > self.options.max_file_bytes) return error.SaveSizeLimitExceeded;
        if (size < checksum_size) return error.PayloadTruncated;
        const body_size = size - checksum_size;

        var chunk: [16 * 1024]u8 = undefined;
        comptime std.debug.assert(chunk.len >= max_save_header_bytes);
        var hasher = std.hash.Wyhash.init(checksum_seed);
        var header: ?GenerationMetadata = null;
        var offset: u64 = 0;
        while (offset < body_size) {
            const part = chunk[0..@intCast(@min(chunk.len, body_size - offset))];
            if (try file.readPositionalAll(io, part, offset) != part.len) return error.PayloadTruncated;
            hasher.update(part);
            // The first chunk always holds the complete header. Its fields are trusted once the checksum matches.
            if (offset == 0) header = try decodeGenerationMetadata(part);
            offset += part.len;
        }
        var stored: [checksum_size]u8 = undefined;
        if (try file.readPositionalAll(io, &stored, body_size) != stored.len) return error.PayloadTruncated;
        if (hasher.final() != std.mem.readInt(u64, &stored, .little)) return error.SaveChecksumMismatch;
        const result = header orelse return error.PayloadTruncated;
        if (result.generation != generation) return error.GenerationMismatch;
        return result;
    }

    fn pruneGenerations(self: *Store, io: std.Io, slot_id: []const u8, current_generation: u64, previous_generation: ?u64) void {
        const path = std.fs.path.join(self.allocator, &.{ self.root_path, slot_id }) catch return;
        defer self.allocator.free(path);
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (iterator.next(io) catch return) |entry| {
            if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "generation-") or !std.mem.endsWith(u8, entry.name, ".sav")) continue;
            const digits = entry.name[11 .. entry.name.len - 4];
            const generation = std.fmt.parseInt(u64, digits, 10) catch continue;
            if (generation == current_generation or (previous_generation != null and generation == previous_generation.?)) continue;
            dir.deleteFile(io, entry.name) catch {};
        }
    }

    fn manifestPath(self: *Store, slot_id: []const u8, name: []const u8) ![]u8 {
        try validateSlotId(slot_id);
        return std.fs.path.join(self.allocator, &.{ self.root_path, slot_id, name });
    }

    fn generationPath(self: *Store, slot_id: []const u8, generation: u64) ![]u8 {
        try validateSlotId(slot_id);
        const filename = try std.fmt.allocPrint(self.allocator, "generation-{d}.sav", .{generation});
        defer self.allocator.free(filename);
        return std.fs.path.join(self.allocator, &.{ self.root_path, slot_id, filename });
    }
};

/// Autosave schedule with explicit coalescing policy.
pub const AutosavePolicy = struct {
    interval_ms: u64 = 5 * 60 * 1000,
    enabled: bool = true,

    /// Returns whether an autosave is due at `now_ms` given the last committed timestamp.
    pub fn isDue(self: AutosavePolicy, now_ms: u64, last_saved_ms: u64) bool {
        return self.enabled and now_ms >= last_saved_ms and now_ms - last_saved_ms >= self.interval_ms;
    }
};

/// In-memory archive of changed regions, independent of which regions currently have ECS entities.
pub const RegionStore = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(RegionSnapshot) = .empty,

    /// Creates an empty region archive.
    pub fn init(allocator: std.mem.Allocator) RegionStore {
        return .{ .allocator = allocator };
    }

    /// Releases all owned region payloads, tombstones, and spawned-object records.
    pub fn deinit(self: *RegionStore) void {
        for (self.entries.items) |region| deinitLoadedRegion(self.allocator, region);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Inserts or replaces a deep copy of one region's mutable state.
    pub fn put(self: *RegionStore, region: RegionSnapshot) !void {
        if (region.id == 0 or region.schema_version == 0) return error.InvalidRegionSnapshot;
        const owned = try cloneRegionSnapshot(self.allocator, region);
        errdefer deinitLoadedRegion(self.allocator, owned);
        for (self.entries.items) |*existing| if (existing.id == region.id) {
            deinitLoadedRegion(self.allocator, existing.*);
            existing.* = owned;
            return;
        };
        try self.entries.append(self.allocator, owned);
    }

    /// Removes and destroys a region snapshot, returning whether it was present.
    pub fn remove(self: *RegionStore, id: StableId) bool {
        for (self.entries.items, 0..) |region, index| if (region.id == id) {
            deinitLoadedRegion(self.allocator, self.entries.orderedRemove(index));
            return true;
        };
        return false;
    }

    /// Returns a borrowed list suitable for one coherent `SaveDocument` generation.
    pub fn snapshots(self: *const RegionStore) []const RegionSnapshot {
        return self.entries.items;
    }

    /// Returns the number of retained changed regions.
    pub fn count(self: *const RegionStore) usize {
        return self.entries.items.len;
    }
};

/// Callback set for preparing an application-specific save load before a no-fail commit.
pub const LoadTransactionHooks = struct {
    context: *anyopaque,
    prepare_fn: *const fn (*anyopaque, std.mem.Allocator, *const LoadedSave) anyerror!*anyopaque,
    /// Commit must not fail; it consumes `prepared` only after every resource and region is ready.
    commit_fn: *const fn (*anyopaque, *anyopaque) void,
};

/// Application transaction boundary that keeps the running game untouched until preparation succeeds.
pub const LoadTransaction = struct {
    /// Prepares temporary world, resource, and service state, then commits it in one no-fail step.
    pub fn apply(allocator: std.mem.Allocator, save: *const LoadedSave, hooks: LoadTransactionHooks) !void {
        const prepared = try hooks.prepare_fn(hooks.context, allocator, save);
        hooks.commit_fn(hooks.context, prepared);
    }
};

/// Owns at most one pending immutable autosave snapshot; new autosaves replace older pending data.
pub const AutosaveCoalescer = struct {
    allocator: std.mem.Allocator,
    max_snapshot_bytes: usize,
    pending: ?OwnedRequest = null,
    active: ?AsyncSave = null,
    coalesced_count: u64 = 0,

    const OwnedRequest = struct {
        slot_id: []u8,
        document: OwnedDocument,

        fn clone(allocator: std.mem.Allocator, slot_id: []const u8, document: SaveDocument) !OwnedRequest {
            const owned_slot = try allocator.dupe(u8, slot_id);
            errdefer allocator.free(owned_slot);
            const owned_document = try OwnedDocument.clone(allocator, document);
            return .{ .slot_id = owned_slot, .document = owned_document };
        }

        fn deinit(self: *OwnedRequest, allocator: std.mem.Allocator) void {
            allocator.free(self.slot_id);
            self.document.deinit(allocator);
            self.* = undefined;
        }
    };

    /// Owns bounded pending autosave data until it is submitted to a task pool or replaced.
    pub fn init(allocator: std.mem.Allocator, max_snapshot_bytes: usize) AutosaveCoalescer {
        return .{ .allocator = allocator, .max_snapshot_bytes = max_snapshot_bytes };
    }

    /// Releases pending data, requests cancellation, and waits for active work to finish.
    /// The task pool that owns the active operation must remain alive through this call.
    pub fn deinit(self: *AutosaveCoalescer) void {
        if (self.pending) |*request| request.deinit(self.allocator);
        if (self.active) |*save| {
            _ = save.cancel();
            save.wait() catch {};
            save.deinit() catch {};
        }
        self.* = undefined;
    }

    /// Queues a scheduler-boundary snapshot, replacing any older pending autosave as one unit.
    pub fn offer(self: *AutosaveCoalescer, slot_id: []const u8, document: SaveDocument) !void {
        try validateSlotId(slot_id);
        if (try documentEncodedSize(document, self.max_snapshot_bytes) > self.max_snapshot_bytes) return error.SaveSizeLimitExceeded;
        var request = try OwnedRequest.clone(self.allocator, slot_id, document);
        errdefer request.deinit(self.allocator);
        if (self.pending) |*old| {
            old.deinit(self.allocator);
            self.coalesced_count += 1;
        }
        self.pending = request;
    }

    /// Starts at most one worker write and reports progress/completion while retaining only the newest pending autosave.
    /// The call that submits a write never performs it; without background workers a later call does, as `AsyncSave.poll`.
    pub fn pump(self: *AutosaveCoalescer, pool: *engine.TaskPool, store: *const Store) !?SaveEvent {
        if (self.active) |*active| {
            _ = active.handle.pump();
            const state = active.progress();
            if (state == .queued or state == .running) return .{ .progress = state };
            const completion = active.report();
            try active.deinit();
            self.active = null;
            return completion;
        }

        const request = self.pending orelse return null;
        const context = try SaveJobContext.clone(self.allocator, store, request.slot_id, request.document.view());
        errdefer SaveJobContext.discard(self.allocator, context);
        const handle = try pool.submitOwned(SaveReceipt, context, runSaveJob, .{ .class = .io, .priority = .low }, SaveJobContext.deinit, null);
        self.pending.?.deinit(self.allocator);
        self.pending = null;
        self.active = .{ .handle = handle };
        return self.active.?.report();
    }

    /// Returns whether one coalesced snapshot is waiting to be submitted.
    pub fn hasPending(self: *const AutosaveCoalescer) bool {
        return self.pending != null;
    }
};

/// One staged resource serializer registered by its owning module or plugin.
pub const ResourceCodec = struct {
    id: StableId,
    schema_version: u32,
    owner_id: u64,
    dependencies: []const StableId = &.{},
    required: bool = true,
    context: *anyopaque,
    capture_fn: *const fn (*anyopaque, std.mem.Allocator) anyerror!?[]u8,
    prepare_fn: *const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror!*anyopaque,
    commit_fn: *const fn (*anyopaque, *anyopaque) void,
    discard_fn: *const fn (*anyopaque, *anyopaque) void,
};

/// Purpose-specific registry for resource persistence codecs; entries can be removed by owner.
pub const ResourceCodecRegistry = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(ResourceCodec) = .empty,

    /// Creates an empty codec registry.
    pub fn init(allocator: std.mem.Allocator) ResourceCodecRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees copied dependency lists. The owner must unregister before its callback code unloads.
    pub fn deinit(self: *ResourceCodecRegistry) void {
        for (self.entries.items) |codec| self.allocator.free(@constCast(codec.dependencies));
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Registers a stable resource codec and validates all declared dependencies and cycles.
    pub fn register(self: *ResourceCodecRegistry, codec: ResourceCodec) !void {
        if (codec.id == 0 or codec.schema_version == 0 or codec.owner_id == 0) return error.InvalidResourceCodec;
        for (self.entries.items) |existing| if (existing.id == codec.id) {
            if (existing.owner_id == codec.owner_id and existing.schema_version == codec.schema_version) return;
            return error.ResourceCodecConflict;
        };
        for (codec.dependencies) |dependency| if (dependency == codec.id or self.find(dependency) == null) return error.MissingResourceCodecDependency;
        const dependencies = try self.allocator.dupe(StableId, codec.dependencies);
        errdefer self.allocator.free(dependencies);
        try self.entries.append(self.allocator, .{ .dependencies = dependencies, .context = codec.context, .capture_fn = codec.capture_fn, .prepare_fn = codec.prepare_fn, .commit_fn = codec.commit_fn, .discard_fn = codec.discard_fn, .id = codec.id, .schema_version = codec.schema_version, .owner_id = codec.owner_id, .required = codec.required });
        self.validateAcyclic() catch |err| {
            const entry = self.entries.pop().?;
            self.allocator.free(@constCast(entry.dependencies));
            return err;
        };
    }

    /// Removes every codec registered by `owner_id` and rejects removal while dependents remain.
    pub fn unregisterByOwner(self: *ResourceCodecRegistry, owner_id: u64) !usize {
        for (self.entries.items) |entry| {
            if (entry.owner_id == owner_id) continue;
            for (entry.dependencies) |dependency| if (self.findOwnedBy(dependency, owner_id)) return error.ResourceCodecDependencyInUse;
        }
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.entries.items.len) {
            if (self.entries.items[index].owner_id == owner_id) {
                const entry = self.entries.orderedRemove(index);
                self.allocator.free(@constCast(entry.dependencies));
                removed += 1;
            } else index += 1;
        }
        return removed;
    }

    /// Captures present resources in dependency order into allocator-owned sections.
    /// Each successful callback must return a buffer allocated by `allocator`.
    pub fn capture(self: *const ResourceCodecRegistry, allocator: std.mem.Allocator) ![]ResourceSection {
        const order = try self.sortedCodecs(allocator);
        defer allocator.free(order);
        var sections: std.ArrayList(ResourceSection) = .empty;
        errdefer {
            for (sections.items) |section| allocator.free(@constCast(section.payload));
            sections.deinit(allocator);
        }
        for (order) |codec| {
            const maybe_payload = try codec.capture_fn(codec.context, allocator);
            if (maybe_payload) |payload| {
                sections.append(allocator, .{ .id = codec.id, .schema_version = codec.schema_version, .required = codec.required, .payload = payload }) catch |err| {
                    allocator.free(payload);
                    return err;
                };
            } else if (codec.required) return error.RequiredResourceMissing;
        }
        return sections.toOwnedSlice(allocator);
    }

    /// Prepares every known section in dependency order and commits only after all preparation succeeds.
    /// Commit callbacks consume staged values and must not fail; discard callbacks release them on error.
    pub fn restoreTransaction(self: *const ResourceCodecRegistry, sections: []const ResourceSection, allocator: std.mem.Allocator) !usize {
        const order = try self.sortedCodecs(allocator);
        defer allocator.free(order);
        var staged: std.ArrayList(StagedResource) = .empty;
        defer staged.deinit(allocator);
        errdefer for (staged.items) |item| item.codec.discard_fn(item.codec.context, item.value);
        for (order) |codec| {
            const section = findResourceSection(sections, codec.id) orelse {
                if (codec.required) return error.RequiredResourceMissing;
                continue;
            };
            for (codec.dependencies) |dependency| if (findResourceSection(sections, dependency) == null) return error.MissingResourceCodecDependency;
            if (section.schema_version != codec.schema_version) return error.UnsupportedResourceSchema;
            const value = try codec.prepare_fn(codec.context, allocator, section.payload);
            staged.append(allocator, .{ .codec = codec, .value = value }) catch |err| {
                codec.discard_fn(codec.context, value);
                return err;
            };
        }
        for (sections) |section| {
            if (self.find(section.id) == null and section.required) return error.UnknownRequiredResource;
        }
        for (staged.items) |item| item.codec.commit_fn(item.codec.context, item.value);
        return staged.items.len;
    }

    fn find(self: *const ResourceCodecRegistry, id: StableId) ?ResourceCodec {
        for (self.entries.items) |entry| if (entry.id == id) return entry;
        return null;
    }

    fn findOwnedBy(self: *const ResourceCodecRegistry, id: StableId, owner_id: u64) bool {
        const entry = self.find(id) orelse return false;
        return entry.owner_id == owner_id;
    }

    fn validateAcyclic(self: *const ResourceCodecRegistry) !void {
        const order = try self.sortedCodecs(self.allocator);
        self.allocator.free(order);
    }

    fn sortedCodecs(self: *const ResourceCodecRegistry, allocator: std.mem.Allocator) ![]ResourceCodec {
        var sorted: std.ArrayList(ResourceCodec) = .empty;
        defer sorted.deinit(allocator);
        var remaining: std.ArrayList(ResourceCodec) = .empty;
        defer remaining.deinit(allocator);
        try remaining.appendSlice(allocator, self.entries.items);
        while (remaining.items.len != 0) {
            var selected: ?usize = null;
            for (remaining.items, 0..) |candidate, index| {
                var ready = true;
                for (candidate.dependencies) |dependency| {
                    if (findCodecIndex(remaining.items, dependency) != null) {
                        ready = false;
                        break;
                    }
                }
                if (ready and (selected == null or candidate.id < remaining.items[selected.?].id)) selected = index;
            }
            const index = selected orelse return error.ResourceCodecDependencyCycle;
            try sorted.append(allocator, remaining.orderedRemove(index));
        }
        return sorted.toOwnedSlice(allocator);
    }
};

const StagedResource = struct { codec: ResourceCodec, value: *anyopaque };

fn findCodecIndex(codecs: []const ResourceCodec, id: StableId) ?usize {
    for (codecs, 0..) |codec, index| if (codec.id == id) return index;
    return null;
}

fn findResourceSection(sections: []const ResourceSection, id: StableId) ?ResourceSection {
    for (sections) |section| if (section.id == id) return section;
    return null;
}

const OwnedDocument = struct {
    game_version: []u8,
    saved_at_unix_ms: u64,
    playtime_ms: u64,
    schema_version: u32,
    world_payload: []u8,
    resources: []ResourceSection,
    regions: []RegionSnapshot,

    fn clone(allocator: std.mem.Allocator, document: SaveDocument) !OwnedDocument {
        const game_version = try allocator.dupe(u8, document.metadata.game_version);
        errdefer allocator.free(game_version);
        const world_payload = try allocator.dupe(u8, document.world_payload);
        errdefer allocator.free(world_payload);
        const resources = try allocator.alloc(ResourceSection, document.resources.len);
        var resource_count: usize = 0;
        errdefer {
            for (resources[0..resource_count]) |resource| allocator.free(resource.payload);
            allocator.free(resources);
        }
        for (document.resources, 0..) |resource, index| {
            resources[index] = .{ .id = resource.id, .schema_version = resource.schema_version, .required = resource.required, .payload = try allocator.dupe(u8, resource.payload) };
            resource_count += 1;
        }
        const regions = try allocator.alloc(RegionSnapshot, document.regions.len);
        var region_count: usize = 0;
        errdefer {
            for (regions[0..region_count]) |region| deinitLoadedRegion(allocator, region);
            allocator.free(regions);
        }
        for (document.regions, 0..) |region, index| {
            const payload = try allocator.dupe(u8, region.payload);
            errdefer allocator.free(payload);
            const tombstones = try allocator.dupe(Tombstone, region.tombstones);
            errdefer allocator.free(tombstones);
            const spawned = try allocator.alloc(SpawnedEntity, region.spawned_entities.len);
            var spawned_count: usize = 0;
            errdefer {
                for (spawned[0..spawned_count]) |record| allocator.free(record.payload);
                allocator.free(spawned);
            }
            for (region.spawned_entities, 0..) |record, record_index| {
                spawned[record_index] = .{ .instance_id = record.instance_id, .content_id = record.content_id, .payload = try allocator.dupe(u8, record.payload) };
                spawned_count += 1;
            }
            regions[index] = .{ .id = region.id, .schema_version = region.schema_version, .payload = payload, .tombstones = tombstones, .spawned_entities = spawned };
            region_count += 1;
        }
        return .{ .game_version = game_version, .saved_at_unix_ms = document.metadata.saved_at_unix_ms, .playtime_ms = document.metadata.playtime_ms, .schema_version = document.metadata.schema_version, .world_payload = world_payload, .resources = resources, .regions = regions };
    }

    fn deinit(self: *OwnedDocument, allocator: std.mem.Allocator) void {
        allocator.free(self.game_version);
        allocator.free(self.world_payload);
        for (self.resources) |resource| allocator.free(@constCast(resource.payload));
        allocator.free(self.resources);
        for (self.regions) |region| deinitLoadedRegion(allocator, region);
        allocator.free(self.regions);
        self.* = undefined;
    }

    fn view(self: *const OwnedDocument) SaveDocument {
        return .{
            .metadata = .{ .game_version = self.game_version, .saved_at_unix_ms = self.saved_at_unix_ms, .playtime_ms = self.playtime_ms, .schema_version = self.schema_version },
            .world_payload = self.world_payload,
            .resources = self.resources,
            .regions = self.regions,
        };
    }
};

const SaveJobContext = struct {
    allocator: std.mem.Allocator,
    root_path: []u8,
    max_file_bytes: usize,
    slot_id: []u8,
    document: OwnedDocument,

    fn clone(allocator: std.mem.Allocator, store: *const Store, slot_id: []const u8, document: SaveDocument) !SaveJobContext {
        const root = try allocator.dupe(u8, store.root_path);
        errdefer allocator.free(root);
        const slot = try allocator.dupe(u8, slot_id);
        errdefer allocator.free(slot);
        const owned_document = try OwnedDocument.clone(allocator, document);
        return .{ .allocator = allocator, .root_path = root, .max_file_bytes = store.options.max_file_bytes, .slot_id = slot, .document = owned_document };
    }

    fn deinit(allocator: std.mem.Allocator, self: *SaveJobContext) void {
        allocator.free(self.root_path);
        allocator.free(self.slot_id);
        self.document.deinit(allocator);
    }

    fn discard(allocator: std.mem.Allocator, context: SaveJobContext) void {
        var owned = context;
        deinit(allocator, &owned);
    }
};

fn runSaveJob(context: SaveJobContext, token: engine.CancellationToken, io: std.Io) !SaveReceipt {
    if (token.isCancelled()) return error.Canceled;
    var store = try Store.init(context.allocator, context.root_path, .{ .max_file_bytes = context.max_file_bytes });
    defer store.deinit();
    if (token.isCancelled()) return error.Canceled;
    return store.save(io, context.slot_id, context.document.view());
}

/// Coarse progress state for worker-backed save operations.
pub const SaveProgress = enum { queued, running, succeeded, failed, cancelled };

/// One terminal result or current progress update from an asynchronous save.
pub const SaveEvent = union(enum) {
    progress: SaveProgress,
    succeeded: SaveReceipt,
    failed: anyerror,
};

/// Caller-owned asynchronous save handle. Release it after completion to reclaim the task context.
pub const AsyncSave = struct {
    handle: engine.TaskHandle(SaveReceipt),
    terminal_reported: bool = false,

    /// Returns the current bounded-task state without blocking or doing work; `poll` advances the save.
    pub fn progress(self: *const AsyncSave) SaveProgress {
        return switch (self.handle.state()) {
            .queued => .queued,
            .running => .running,
            .succeeded, .taken => .succeeded,
            .failed => .failed,
            .cancelled => .cancelled,
        };
    }

    /// Returns progress while queued or running, one terminal outcome, then `null`. When the task pool cannot run
    /// work in the background, a call runs one queued task itself; see `engine.TaskPool.pump`.
    pub fn poll(self: *AsyncSave) ?SaveEvent {
        if (self.terminal_reported) return null;
        _ = self.handle.pump();
        return self.report();
    }

    /// `poll` without running queued work.
    fn report(self: *AsyncSave) ?SaveEvent {
        if (self.terminal_reported) return null;
        const state = self.progress();
        if (state == .queued or state == .running) return .{ .progress = state };
        self.terminal_reported = true;
        const receipt = self.handle.take() catch |err| return .{ .failed = err };
        return .{ .succeeded = receipt };
    }

    /// Requests cooperative cancellation before the file transaction begins.
    pub fn cancel(self: *AsyncSave) bool {
        return self.handle.cancel();
    }

    /// Blocks until the save callback has completed, driving a manual pool when applicable.
    pub fn wait(self: *AsyncSave) !void {
        try self.handle.wait();
    }

    /// Releases the handle and owned snapshot context; the task must already be complete.
    pub fn deinit(self: *AsyncSave) !void {
        try self.handle.deinit();
        self.* = undefined;
    }
};

const Manifest = struct { generation: u64 };
const CommittedManifest = struct { manifest: Manifest, bytes: []u8 };
/// Fixed-size copy of the fields at the start of a save file.
const GenerationMetadata = struct {
    generation: u64,
    schema_version: u32,
    saved_at_unix_ms: u64,
    playtime_ms: u64,
    game_version: [max_game_version_bytes]u8,
    game_version_len: usize,
};
/// Magic, format version, generation, schema version, two timestamps, and the sized game version.
const max_save_header_bytes = save_magic.len + 4 + 8 + 4 + 8 + 8 + 8 + max_game_version_bytes;
const PublishStep = enum { generation_published, previous_pointer_published, current_pointer_published };

fn injectFailpoint(fail_after: ?PublishStep, step: PublishStep) !void {
    if (fail_after == step) return error.SimulatedSaveInterruption;
}

/// Returns the errors that say nothing about the file being read. The others mean that it is missing or damaged.
fn rethrowTransient(err: anyerror) error{ OutOfMemory, Canceled }!void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {},
    }
}

fn readCommittedManifest(store: *Store, io: std.Io, slot_id: []const u8, path: []const u8) !?CommittedManifest {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, store.allocator, .limited(64)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const manifest = decodeManifest(bytes) catch {
        store.allocator.free(bytes);
        return null;
    };
    var loaded = store.loadGeneration(io, slot_id, manifest.generation) catch |err| {
        store.allocator.free(bytes);
        // A valid generation taken for a damaged one would have its number, and so its file, reused.
        try rethrowTransient(err);
        return null;
    };
    loaded.deinit();
    return .{ .manifest = manifest, .bytes = bytes };
}

fn validateSlotId(slot_id: []const u8) !void {
    if (!isValidSlotId(slot_id)) return error.InvalidSlotId;
}

fn pathExists(io: std.Io, path: []const u8) !bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn isValidSlotId(slot_id: []const u8) bool {
    if (slot_id.len == 0 or slot_id.len > max_slot_name_bytes or std.mem.eql(u8, slot_id, ".") or std.mem.eql(u8, slot_id, "..")) return false;
    for (slot_id) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    return true;
}

fn documentEncodedSize(document: SaveDocument, limit: usize) !usize {
    if (document.metadata.game_version.len == 0 or document.metadata.game_version.len > max_game_version_bytes) return error.InvalidGameVersion;
    if (document.metadata.schema_version == 0) return error.InvalidSaveSchema;
    var total: usize = 64;
    total = try addLimited(total, document.metadata.game_version.len, limit);
    total = try addLimited(total, document.world_payload.len, limit);
    if (document.resources.len > max_sections or document.regions.len > max_sections) return error.SectionLimitExceeded;
    for (document.resources) |resource| {
        if (resource.id == 0 or resource.schema_version == 0) return error.InvalidResourceSection;
        total = try addLimited(total, 32 + resource.payload.len, limit);
    }
    for (document.regions) |region| {
        if (region.id == 0 or region.schema_version == 0 or region.tombstones.len > max_sections or region.spawned_entities.len > max_sections) return error.InvalidRegionSnapshot;
        total = try addLimited(total, 32 + region.payload.len, limit);
        const tombstone_bytes = std.math.mul(usize, region.tombstones.len, 2 * @sizeOf(StableId)) catch return error.SaveSizeLimitExceeded;
        total = try addLimited(total, tombstone_bytes, limit);
        for (region.tombstones) |tombstone| if (tombstone.content_id == 0) return error.InvalidTombstone;
        for (region.spawned_entities) |spawned| {
            if (spawned.instance_id == 0 or spawned.content_id == 0) return error.InvalidSpawnedEntity;
            total = try addLimited(total, 40 + spawned.payload.len, limit);
        }
    }
    return addLimited(total, checksum_size, limit);
}

fn addLimited(current: usize, extra: usize, limit: usize) !usize {
    if (extra > limit or current > limit - extra) return error.SaveSizeLimitExceeded;
    return current + extra;
}

fn encodeSave(allocator: std.mem.Allocator, generation: u64, document: SaveDocument, limit: usize) ![]u8 {
    _ = try documentEncodedSize(document, limit);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try appendBytes(allocator, &bytes, save_magic, limit);
    try appendInt(allocator, &bytes, format_version, limit);
    try appendInt(allocator, &bytes, generation, limit);
    try appendInt(allocator, &bytes, document.metadata.schema_version, limit);
    try appendInt(allocator, &bytes, document.metadata.saved_at_unix_ms, limit);
    try appendInt(allocator, &bytes, document.metadata.playtime_ms, limit);
    try appendSizedBytes(allocator, &bytes, document.metadata.game_version, limit);
    try appendSizedBytes(allocator, &bytes, document.world_payload, limit);
    try appendInt(allocator, &bytes, @as(u32, @intCast(document.resources.len)), limit);
    for (document.resources) |resource| {
        try appendInt(allocator, &bytes, resource.id, limit);
        try appendInt(allocator, &bytes, resource.schema_version, limit);
        try appendInt(allocator, &bytes, @as(u8, if (resource.required) 1 else 0), limit);
        try appendSizedBytes(allocator, &bytes, resource.payload, limit);
    }
    try appendInt(allocator, &bytes, @as(u32, @intCast(document.regions.len)), limit);
    for (document.regions) |region| {
        try appendInt(allocator, &bytes, region.id, limit);
        try appendInt(allocator, &bytes, region.schema_version, limit);
        try appendSizedBytes(allocator, &bytes, region.payload, limit);
        try appendInt(allocator, &bytes, @as(u32, @intCast(region.tombstones.len)), limit);
        for (region.tombstones) |tombstone| {
            try appendInt(allocator, &bytes, tombstone.content_id, limit);
            try appendInt(allocator, &bytes, tombstone.instance_id, limit);
        }
        try appendInt(allocator, &bytes, @as(u32, @intCast(region.spawned_entities.len)), limit);
        for (region.spawned_entities) |spawned| {
            try appendInt(allocator, &bytes, spawned.instance_id, limit);
            try appendInt(allocator, &bytes, spawned.content_id, limit);
            try appendSizedBytes(allocator, &bytes, spawned.payload, limit);
        }
    }
    const checksum = hash(bytes.items);
    try appendInt(allocator, &bytes, checksum, limit);
    return bytes.toOwnedSlice(allocator);
}

const SaveHeader = struct { generation: u64, metadata: SlotMetadata };

/// Reads the fields after the magic. The game version borrows from the reader's data.
fn readSaveHeader(reader: *Reader) !SaveHeader {
    if (try reader.readInt(u32) != format_version) return error.UnsupportedSaveVersion;
    const generation = try reader.readInt(u64);
    const schema_version = try reader.readInt(u32);
    if (schema_version == 0) return error.InvalidSaveSchema;
    const saved_at_unix_ms = try reader.readInt(u64);
    const playtime_ms = try reader.readInt(u64);
    const game_version = try reader.readSlice(max_game_version_bytes);
    if (game_version.len == 0) return error.InvalidGameVersion;
    return .{
        .generation = generation,
        .metadata = .{ .game_version = game_version, .saved_at_unix_ms = saved_at_unix_ms, .playtime_ms = playtime_ms, .schema_version = schema_version },
    };
}

fn decodeGenerationMetadata(bytes: []const u8) !GenerationMetadata {
    if (!std.mem.startsWith(u8, bytes, save_magic)) return error.InvalidSaveHeader;
    var reader = Reader{ .data = bytes, .cursor = save_magic.len };
    const header = try readSaveHeader(&reader);
    const metadata = header.metadata;
    var result: GenerationMetadata = .{
        .generation = header.generation,
        .schema_version = metadata.schema_version,
        .saved_at_unix_ms = metadata.saved_at_unix_ms,
        .playtime_ms = metadata.playtime_ms,
        .game_version = undefined,
        .game_version_len = metadata.game_version.len,
    };
    @memcpy(result.game_version[0..metadata.game_version.len], metadata.game_version);
    return result;
}

fn decodeSave(allocator: std.mem.Allocator, bytes: []const u8, limit: usize) !LoadedSave {
    if (bytes.len > limit) return error.SaveSizeLimitExceeded;
    if (bytes.len < save_magic.len + 4 + 8 + checksum_size) return error.PayloadTruncated;
    if (!std.mem.eql(u8, bytes[0..save_magic.len], save_magic)) return error.InvalidSaveHeader;
    const expected_checksum = readChecksum(bytes);
    if (hash(bytes[0 .. bytes.len - checksum_size]) != expected_checksum) return error.SaveChecksumMismatch;
    var reader = Reader{ .data = bytes[0 .. bytes.len - checksum_size], .cursor = save_magic.len };
    const header = try readSaveHeader(&reader);
    const game_version = try allocator.dupe(u8, header.metadata.game_version);
    errdefer allocator.free(game_version);
    const world_payload = try reader.readBlob(allocator, limit);
    errdefer allocator.free(world_payload);

    const resource_count = try reader.readCount();
    const resources = try allocator.alloc(ResourceSection, resource_count);
    var resources_read: usize = 0;
    errdefer {
        for (resources[0..resources_read]) |section| allocator.free(@constCast(section.payload));
        allocator.free(resources);
    }
    for (resources, 0..) |*section, index| {
        _ = index;
        const id = try reader.readInt(StableId);
        const section_version = try reader.readInt(u32);
        const flags = try reader.readInt(u8);
        if (id == 0 or section_version == 0 or flags > 1) return error.InvalidResourceSection;
        for (resources[0..resources_read]) |previous| if (previous.id == id) return error.DuplicateResourceSection;
        const payload = try reader.readBlob(allocator, limit);
        section.* = .{ .id = id, .schema_version = section_version, .required = flags == 1, .payload = payload };
        resources_read += 1;
    }

    const region_count = try reader.readCount();
    const regions = try allocator.alloc(RegionSnapshot, region_count);
    var regions_read: usize = 0;
    errdefer {
        for (regions[0..regions_read]) |region| deinitLoadedRegion(allocator, region);
        allocator.free(regions);
    }
    for (regions, 0..) |*region, index| {
        _ = index;
        const id = try reader.readInt(StableId);
        const region_version = try reader.readInt(u32);
        if (id == 0 or region_version == 0) return error.InvalidRegionSnapshot;
        for (regions[0..regions_read]) |previous| if (previous.id == id) return error.DuplicateRegionSnapshot;
        const payload = try reader.readBlob(allocator, limit);
        errdefer allocator.free(@constCast(payload));
        const tombstone_count = try reader.readCount();
        const tombstones = try allocator.alloc(Tombstone, tombstone_count);
        errdefer allocator.free(tombstones);
        for (tombstones) |*tombstone| {
            tombstone.* = .{ .content_id = try reader.readInt(StableId), .instance_id = try reader.readInt(StableId) };
            if (tombstone.content_id == 0) return error.InvalidTombstone;
        }
        const spawned_count = try reader.readCount();
        const spawned = try allocator.alloc(SpawnedEntity, spawned_count);
        var spawned_read: usize = 0;
        errdefer {
            for (spawned[0..spawned_read]) |record| allocator.free(@constCast(record.payload));
            allocator.free(spawned);
        }
        for (spawned) |*record| {
            const instance_id = try reader.readInt(StableId);
            const content_id = try reader.readInt(StableId);
            if (instance_id == 0 or content_id == 0) return error.InvalidSpawnedEntity;
            record.* = .{ .instance_id = instance_id, .content_id = content_id, .payload = try reader.readBlob(allocator, limit) };
            spawned_read += 1;
        }
        region.* = .{ .id = id, .schema_version = region_version, .payload = payload, .tombstones = tombstones, .spawned_entities = spawned };
        regions_read += 1;
    }
    if (reader.cursor != reader.data.len) return error.TrailingSaveData;
    return .{
        .allocator = allocator,
        .generation = header.generation,
        .metadata = .{ .game_version = game_version, .saved_at_unix_ms = header.metadata.saved_at_unix_ms, .playtime_ms = header.metadata.playtime_ms, .schema_version = header.metadata.schema_version },
        .game_version_owned = game_version,
        .world_payload = world_payload,
        .resources = resources,
        .regions = regions,
    };
}

fn deinitLoadedRegion(allocator: std.mem.Allocator, region: RegionSnapshot) void {
    allocator.free(@constCast(region.payload));
    allocator.free(@constCast(region.tombstones));
    for (region.spawned_entities) |record| allocator.free(@constCast(record.payload));
    allocator.free(@constCast(region.spawned_entities));
}

fn cloneRegionSnapshot(allocator: std.mem.Allocator, source: RegionSnapshot) !RegionSnapshot {
    const payload = try allocator.dupe(u8, source.payload);
    errdefer allocator.free(payload);
    const tombstones = try allocator.dupe(Tombstone, source.tombstones);
    errdefer allocator.free(tombstones);
    const spawned = try allocator.alloc(SpawnedEntity, source.spawned_entities.len);
    var spawned_count: usize = 0;
    errdefer {
        for (spawned[0..spawned_count]) |record| allocator.free(@constCast(record.payload));
        allocator.free(spawned);
    }
    for (source.spawned_entities, 0..) |record, index| {
        spawned[index] = .{ .instance_id = record.instance_id, .content_id = record.content_id, .payload = try allocator.dupe(u8, record.payload) };
        spawned_count += 1;
    }
    return .{ .id = source.id, .schema_version = source.schema_version, .payload = payload, .tombstones = tombstones, .spawned_entities = spawned };
}

fn encodeManifest(allocator: std.mem.Allocator, manifest: Manifest) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, manifest_magic);
    try appendInt(allocator, &bytes, format_version, 64);
    try appendInt(allocator, &bytes, manifest.generation, 64);
    const checksum = hash(bytes.items);
    try appendInt(allocator, &bytes, checksum, 64);
    return bytes.toOwnedSlice(allocator);
}

fn decodeManifest(bytes: []const u8) !Manifest {
    if (bytes.len != manifest_magic.len + 4 + 8 + checksum_size) return error.InvalidSaveManifest;
    if (!std.mem.eql(u8, bytes[0..manifest_magic.len], manifest_magic)) return error.InvalidSaveManifest;
    if (hash(bytes[0 .. bytes.len - checksum_size]) != readChecksum(bytes)) return error.SaveChecksumMismatch;
    var reader = Reader{ .data = bytes[0 .. bytes.len - checksum_size], .cursor = manifest_magic.len };
    if (try reader.readInt(u32) != format_version) return error.UnsupportedSaveVersion;
    const generation = try reader.readInt(u64);
    if (generation == 0) return error.InvalidSaveManifest;
    return .{ .generation = generation };
}

fn encodeSettings(allocator: std.mem.Allocator, payload: []const u8, limit: usize) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try appendBytes(allocator, &bytes, settings_magic, limit);
    try appendInt(allocator, &bytes, format_version, limit);
    try appendSizedBytes(allocator, &bytes, payload, limit);
    try appendInt(allocator, &bytes, hash(bytes.items), limit);
    return bytes.toOwnedSlice(allocator);
}

fn decodeSettings(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (bytes.len < settings_magic.len + 4 + 8 + checksum_size) return error.PayloadTruncated;
    if (!std.mem.eql(u8, bytes[0..settings_magic.len], settings_magic)) return error.InvalidSettingsHeader;
    if (hash(bytes[0 .. bytes.len - checksum_size]) != readChecksum(bytes)) return error.SaveChecksumMismatch;
    var reader = Reader{ .data = bytes[0 .. bytes.len - checksum_size], .cursor = settings_magic.len };
    if (try reader.readInt(u32) != format_version) return error.UnsupportedSaveVersion;
    const payload = try reader.readBlob(allocator, bytes.len);
    if (reader.cursor != reader.data.len) {
        allocator.free(payload);
        return error.TrailingSaveData;
    }
    return payload;
}

fn writeAtomic(io: std.Io, path: []const u8, bytes: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    var atomic_file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic_file.deinit(io);
    try atomic_file.file.writeStreamingAll(io, bytes);
    try atomic_file.file.sync(io);
    try atomic_file.replace(io);
}

fn appendBytes(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, limit: usize) !void {
    _ = try addLimited(out.items.len, bytes.len, limit);
    try out.appendSlice(allocator, bytes);
}

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: anytype, limit: usize) !void {
    const T = @TypeOf(value);
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try appendBytes(allocator, out, &bytes, limit);
}

fn appendSizedBytes(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, limit: usize) !void {
    try appendInt(allocator, out, @as(u64, @intCast(bytes.len)), limit);
    try appendBytes(allocator, out, bytes, limit);
}

fn hash(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(checksum_seed, bytes);
}

fn readChecksum(bytes: []const u8) u64 {
    return std.mem.readInt(u64, bytes[bytes.len - checksum_size ..][0..checksum_size], .little);
}

const Reader = struct {
    data: []const u8,
    cursor: usize,

    fn readInt(self: *Reader, comptime T: type) !T {
        if (self.cursor > self.data.len or self.data.len - self.cursor < @sizeOf(T)) return error.PayloadTruncated;
        const value = std.mem.readInt(T, self.data[self.cursor..][0..@sizeOf(T)], .little);
        self.cursor += @sizeOf(T);
        return value;
    }

    fn readBlob(self: *Reader, allocator: std.mem.Allocator, limit: usize) ![]u8 {
        return allocator.dupe(u8, try self.readSlice(limit));
    }

    /// Reads a length-prefixed value that borrows from `data`.
    fn readSlice(self: *Reader, limit: usize) ![]const u8 {
        const length_u64 = try self.readInt(u64);
        const length = std.math.cast(usize, length_u64) orelse return error.SaveSizeLimitExceeded;
        if (length > limit) return error.SaveSizeLimitExceeded;
        if (self.cursor > self.data.len or self.data.len - self.cursor < length) return error.PayloadTruncated;
        const value = self.data[self.cursor .. self.cursor + length];
        self.cursor += length;
        return value;
    }

    fn readCount(self: *Reader) !usize {
        const count = try self.readInt(u32);
        if (count > max_sections) return error.SectionLimitExceeded;
        return count;
    }
};

test "save slots roundtrip metadata resources regions settings and backups" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "save-slots" });
    defer testing.allocator.free(root);
    const backup = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "backup.zsav" });
    defer testing.allocator.free(backup);

    var store = try Store.init(testing.allocator, root, .{});
    defer store.deinit();
    const resources = [_]ResourceSection{.{ .id = 0x11, .schema_version = 2, .payload = "resource-state" }};
    const tombstones = [_]Tombstone{.{ .content_id = 0xA1, .instance_id = 0xA2 }};
    const spawned = [_]SpawnedEntity{.{ .instance_id = 0xB1, .content_id = 0xB2, .payload = "spawned-state" }};
    const regions = [_]RegionSnapshot{.{ .id = 0xC1, .payload = "region-state", .tombstones = &tombstones, .spawned_entities = &spawned }};
    const document = SaveDocument{
        .metadata = .{ .game_version = "1.4.0", .saved_at_unix_ms = 123456, .playtime_ms = 98765, .schema_version = 4 },
        .world_payload = "world-state",
        .resources = &resources,
        .regions = &regions,
    };

    const receipt = try store.create(testing.io, "slot_1", document);
    try testing.expectEqual(@as(u64, 1), receipt.generation);
    try testing.expectError(error.SlotAlreadyExists, store.create(testing.io, "slot_1", document));
    var loaded = try store.load(testing.io, "slot_1");
    defer loaded.deinit();
    try testing.expectEqualStrings("1.4.0", loaded.metadata.game_version);
    try testing.expectEqual(@as(u64, 123456), loaded.metadata.saved_at_unix_ms);
    try testing.expectEqual(@as(u64, 98765), loaded.metadata.playtime_ms);
    try testing.expectEqual(@as(u32, 4), loaded.metadata.schema_version);
    try testing.expectEqualStrings("world-state", loaded.world_payload);
    try testing.expectEqualStrings("resource-state", loaded.resources[0].payload);
    try testing.expectEqual(@as(StableId, 0x11), loaded.resources[0].id);
    try testing.expectEqualStrings("region-state", loaded.regions[0].payload);
    try testing.expectEqual(@as(StableId, 0xA1), loaded.regions[0].tombstones[0].content_id);
    try testing.expectEqualStrings("spawned-state", loaded.regions[0].spawned_entities[0].payload);

    var reopened_store = try Store.init(testing.allocator, root, .{});
    defer reopened_store.deinit();
    var restarted = try reopened_store.load(testing.io, "slot_1");
    defer restarted.deinit();
    try testing.expectEqualStrings("world-state", restarted.world_payload);

    var slots = try store.list(testing.io);
    defer slots.deinit();
    try testing.expectEqual(@as(usize, 1), slots.items.len);
    try testing.expectEqualStrings("slot_1", slots.items[0].id);
    try testing.expectEqualStrings("1.4.0", slots.items[0].metadata.game_version);

    try store.saveSettings(testing.io, "language=pt-BR");
    const settings = (try store.loadSettings(testing.io)).?;
    defer testing.allocator.free(settings);
    try testing.expectEqualStrings("language=pt-BR", settings);

    try store.exportSlot(testing.io, "slot_1", backup);
    const imported = try store.importSlot(testing.io, "slot_backup", backup);
    try testing.expectEqual(@as(u64, 1), imported.generation);
    var imported_save = try store.load(testing.io, "slot_backup");
    defer imported_save.deinit();
    try testing.expectEqualStrings("world-state", imported_save.world_payload);

    try testing.expectError(error.InvalidSlotId, store.save(testing.io, "../escape", document));
    try store.delete(testing.io, "slot_backup");
    try testing.expectError(error.SaveSlotNotFound, store.load(testing.io, "slot_backup"));
}

test "failed or interrupted publication preserves the previous committed generation" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "atomic-saves" });
    defer testing.allocator.free(root);
    var store = try Store.init(testing.allocator, root, .{});
    defer store.deinit();
    const first = SaveDocument{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 1 }, .world_payload = "good-generation" };
    const second = SaveDocument{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 2 }, .world_payload = "candidate-generation" };
    _ = try store.create(testing.io, "main", first);
    try testing.expectError(error.SimulatedSaveInterruption, store.saveInternal(testing.io, "main", second, .generation_published, false));
    try testing.expectError(error.SimulatedSaveInterruption, store.saveInternal(testing.io, "main", second, .previous_pointer_published, false));

    var old_save = try store.load(testing.io, "main");
    defer old_save.deinit();
    try testing.expectEqual(@as(u64, 1), old_save.generation);
    try testing.expectEqualStrings("good-generation", old_save.world_payload);

    _ = try store.save(testing.io, "main", second);
    try testing.expectError(error.SimulatedSaveInterruption, store.saveInternal(testing.io, "main", first, .current_pointer_published, false));
    var committed_before_crash = try store.load(testing.io, "main");
    defer committed_before_crash.deinit();
    try testing.expectEqual(@as(u64, 3), committed_before_crash.generation);
    try testing.expectEqualStrings("good-generation", committed_before_crash.world_payload);

    const generation_three = try store.generationPath("main", 3);
    defer testing.allocator.free(generation_three);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = generation_three, .data = "truncated" });
    var recovered = try store.load(testing.io, "main");
    defer recovered.deinit();
    try testing.expect(recovered.recovered_previous_generation);
    try testing.expectEqual(@as(u64, 2), recovered.generation);
    try testing.expectEqualStrings("candidate-generation", recovered.world_payload);
}

fn listOnce(allocator: std.mem.Allocator, root: []const u8, expected: usize) !void {
    var store = try Store.init(allocator, root, .{});
    defer store.deinit();
    var slots = try store.list(std.testing.io);
    defer slots.deinit();
    try std.testing.expectEqual(expected, slots.items.len);
}

fn loadOnce(allocator: std.mem.Allocator, root: []const u8, generation: u64) !void {
    var store = try Store.init(allocator, root, .{});
    defer store.deinit();
    var loaded = try store.load(std.testing.io, "main");
    defer loaded.deinit();
    try std.testing.expectEqual(generation, loaded.generation);
}

test "running out of memory is reported and leaks nothing while listing, loading and saving" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "oom-saves" });
    defer testing.allocator.free(root);
    var store = try Store.init(testing.allocator, root, .{});
    defer store.deinit();
    const document = SaveDocument{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 1 }, .world_payload = "world" };
    _ = try store.create(testing.io, "main", document);
    _ = try store.save(testing.io, "main", document);
    _ = try store.create(testing.io, "second", document);

    try testing.checkAllAllocationFailures(testing.allocator, listOnce, .{ root, @as(usize, 2) });
    // Falling back to the older generation is for damaged files, not for a failed allocation.
    try testing.checkAllAllocationFailures(testing.allocator, loadOnce, .{ root, @as(u64, 2) });
}

test "a save too large for the allocator is not mistaken for a damaged one" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "large-save" });
    defer testing.allocator.free(root);
    var store = try Store.init(testing.allocator, root, .{});
    defer store.deinit();
    const large: [65536]u8 = @splat(1);
    const metadata: SlotMetadata = .{ .game_version = "1", .saved_at_unix_ms = 1 };
    _ = try store.create(testing.io, "main", .{ .metadata = metadata, .world_payload = "small" });
    _ = try store.save(testing.io, "main", .{ .metadata = metadata, .world_payload = &large });

    // The older, small generation fits in this allocator. The current one does not.
    var storage: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var limited = try Store.init(fixed.allocator(), root, .{});
    defer limited.deinit();
    try testing.expectError(error.OutOfMemory, limited.load(testing.io, "main"));
    // Taking the current generation for damaged would make the next save overwrite its file.
    try testing.expectError(error.OutOfMemory, limited.save(testing.io, "main", .{ .metadata = metadata, .world_payload = "new" }));
    var loaded = try store.load(testing.io, "main");
    defer loaded.deinit();
    try testing.expectEqual(@as(u64, 2), loaded.generation);
    try testing.expectEqualSlices(u8, &large, loaded.world_payload);
}

test "listing reads metadata in constant memory and still leaves out damaged saves" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "list-saves" });
    defer testing.allocator.free(root);
    var store = try Store.init(testing.allocator, root, .{ .max_file_bytes = 512 * 1024 });
    defer store.deinit();
    // Sizes around the read chunk, so the checksum and the metadata cross chunk boundaries.
    const large: [200_000]u8 = @splat(7);
    const version: [max_game_version_bytes]u8 = @splat('v');
    const metadata: SlotMetadata = .{ .game_version = &version, .saved_at_unix_ms = 11, .playtime_ms = 22, .schema_version = 3 };
    for ([_]usize{ 0, 1, 16_000, 16_384, 200_000 }) |size| {
        _ = try store.save(testing.io, "large", .{ .metadata = metadata, .world_payload = large[0..size] });
        var storage: [8 * 1024]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        var limited = try Store.init(fixed.allocator(), root, .{});
        defer limited.deinit();
        var slots = try limited.list(testing.io);
        defer slots.deinit();
        try testing.expectEqual(@as(usize, 1), slots.items.len);
        try testing.expectEqualStrings(&version, slots.items[0].metadata.game_version);
        try testing.expectEqual(@as(u64, 11), slots.items[0].metadata.saved_at_unix_ms);
        try testing.expectEqual(@as(u64, 22), slots.items[0].metadata.playtime_ms);
        try testing.expectEqual(@as(u32, 3), slots.items[0].metadata.schema_version);
    }

    // One changed payload byte: the slot falls back to its previous generation, then disappears.
    for ([_]u64{ 5, 4 }) |generation| {
        const path = try store.generationPath("large", generation);
        defer testing.allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(512 * 1024));
        defer testing.allocator.free(bytes);
        bytes[bytes.len / 2] ^= 1;
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes });
        var slots = try store.list(testing.io);
        defer slots.deinit();
        if (generation == 5) {
            try testing.expectEqual(@as(u64, 4), slots.items[0].generation);
        } else try testing.expectEqual(@as(usize, 0), slots.items.len);
    }

    // Truncated and oversized files are damaged too.
    _ = try store.create(testing.io, "other", .{ .metadata = metadata, .world_payload = &large });
    var small_limit = try Store.init(testing.allocator, root, .{ .max_file_bytes = 1024 });
    defer small_limit.deinit();
    var none = try small_limit.list(testing.io);
    defer none.deinit();
    try testing.expectEqual(@as(usize, 0), none.items.len);
    const other = try store.generationPath("other", 1);
    defer testing.allocator.free(other);
    for ([_][]const u8{ "", "ZENGYSAV", save_magic ++ "0123456789012345678901234567890123456789" }) |data| {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = other, .data = data });
        var slots = try store.list(testing.io);
        defer slots.deinit();
        try testing.expectEqual(@as(usize, 0), slots.items.len);
    }
}

test "resource codecs capture in dependency order and rollback failed preparations" {
    const testing = std.testing;
    const State = struct {
        value: u32 = 7,
        fail_prepare_on_call: ?u32 = null,
        prepare_calls: u32 = 0,
        commits: u32 = 0,
        discards: u32 = 0,
        order: [4]u128 = @splat(0),
        order_count: usize = 0,
        allocator: std.mem.Allocator,

        fn capture(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, self.value, .little);
            return try allocator.dupe(u8, &bytes);
        }

        fn prepare(ctx: *anyopaque, allocator: std.mem.Allocator, payload: []const u8) anyerror!*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.prepare_calls += 1;
            if (self.fail_prepare_on_call == self.prepare_calls) return error.SimulatedPrepareFailure;
            const staged = try allocator.create(u32);
            staged.* = std.mem.readInt(u32, payload[0..4], .little);
            return staged;
        }

        fn commit(ctx: *anyopaque, staged: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const value: *u32 = @ptrCast(@alignCast(staged));
            self.value = value.*;
            self.commits += 1;
            self.allocator.destroy(value);
        }

        fn discard(ctx: *anyopaque, staged: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const value: *u32 = @ptrCast(@alignCast(staged));
            self.discards += 1;
            self.allocator.destroy(value);
        }
    };

    var state = State{ .allocator = testing.allocator };
    var codecs = ResourceCodecRegistry.init(testing.allocator);
    defer codecs.deinit();
    const base = ResourceCodec{ .id = 10, .schema_version = 1, .owner_id = 100, .context = &state, .capture_fn = State.capture, .prepare_fn = State.prepare, .commit_fn = State.commit, .discard_fn = State.discard };
    const dependent = ResourceCodec{ .id = 20, .schema_version = 1, .owner_id = 101, .dependencies = &.{10}, .context = &state, .capture_fn = State.capture, .prepare_fn = State.prepare, .commit_fn = State.commit, .discard_fn = State.discard };
    try codecs.register(base);
    try codecs.register(dependent);
    const captured = try codecs.capture(testing.allocator);
    defer {
        for (captured) |section| testing.allocator.free(@constCast(section.payload));
        testing.allocator.free(captured);
    }
    try testing.expectEqual(@as(usize, 2), captured.len);
    try testing.expectEqual(@as(StableId, 10), captured[0].id);
    try testing.expectEqual(@as(StableId, 20), captured[1].id);

    state.value = 99;
    state.fail_prepare_on_call = 2;
    state.prepare_calls = 0;
    try testing.expectError(error.SimulatedPrepareFailure, codecs.restoreTransaction(captured, testing.allocator));
    try testing.expectEqual(@as(u32, 99), state.value);
    try testing.expectEqual(@as(u32, 1), state.discards);
    state.fail_prepare_on_call = null;
    state.prepare_calls = 0;
    try testing.expectEqual(@as(usize, 2), try codecs.restoreTransaction(captured, testing.allocator));
    try testing.expectEqual(@as(u32, 7), state.value);
    try testing.expectEqual(@as(u32, 2), state.commits);
    try testing.expectError(error.ResourceCodecDependencyInUse, codecs.unregisterByOwner(100));
    try testing.expectEqual(@as(usize, 1), try codecs.unregisterByOwner(101));
    try testing.expectEqual(@as(usize, 1), try codecs.unregisterByOwner(100));
}

test "region archive owns mutable changes independently from resident world state" {
    const testing = std.testing;
    var regions = RegionStore.init(testing.allocator);
    defer regions.deinit();
    var payload = [_]u8{ 1, 2, 3 };
    const initial = RegionSnapshot{ .id = 42, .payload = &payload, .tombstones = &.{.{ .content_id = 91 }} };
    try regions.put(initial);
    payload[0] = 9;
    try testing.expectEqual(@as(usize, 1), regions.count());
    try testing.expectEqual(@as(u8, 1), regions.snapshots()[0].payload[0]);

    try regions.put(.{ .id = 42, .payload = "updated" });
    try testing.expectEqualStrings("updated", regions.snapshots()[0].payload);
    try testing.expect(regions.remove(42));
    try testing.expectEqual(@as(usize, 0), regions.count());
}

test "autosave snapshots are bounded, coalesced, copied, and cancellable" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "async-saves" });
    defer testing.allocator.free(root);
    var store = try Store.init(testing.allocator, root, .{});
    defer store.deinit();
    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{ .worker_count = 0 });
    defer pool.deinit();

    var cancel_job = try store.saveAsync(&pool, "cancelled", .{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 1 }, .world_payload = "discard" });
    try testing.expect(cancel_job.cancel());
    _ = try pool.runPending();
    const cancelled = cancel_job.poll().?;
    try testing.expect(cancelled == .failed and cancelled.failed == error.Canceled);
    try cancel_job.deinit();
    try testing.expectError(error.SaveSlotNotFound, store.load(testing.io, "cancelled"));

    var coalescer = AutosaveCoalescer.init(testing.allocator, 1024);
    defer coalescer.deinit();
    var first: [8]u8 = @splat(1);
    try coalescer.offer("autosave", .{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 2 }, .world_payload = &first });
    first = @splat(2);
    try coalescer.offer("autosave", .{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 3 }, .world_payload = &first });
    try testing.expectEqual(@as(u64, 1), coalescer.coalesced_count);
    first = @splat(3);
    const queued = (try coalescer.pump(&pool, &store)).?;
    try testing.expect(queued == .progress and queued.progress == .queued);
    first = @splat(3);
    try coalescer.offer("autosave", .{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 4 }, .world_payload = &first });
    first = @splat(4);
    try coalescer.offer("autosave", .{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 5 }, .world_payload = &first });
    _ = try pool.runPending();
    const first_completion = (try coalescer.pump(&pool, &store)).?;
    try testing.expect(first_completion == .succeeded);
    const next_queued = (try coalescer.pump(&pool, &store)).?;
    try testing.expect(next_queued == .progress and next_queued.progress == .queued);
    _ = try pool.runPending();
    const outcome = (try coalescer.pump(&pool, &store)).?;
    try testing.expect(outcome == .succeeded);
    var autosave = try store.load(testing.io, "autosave");
    defer autosave.deinit();
    try testing.expectEqual(@as(u64, 2), autosave.generation);
    const expected: [8]u8 = @splat(4);
    try testing.expectEqualSlices(u8, &expected, autosave.world_payload);
}

test "polled saves finish when the I/O implementation cannot start any worker" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "polled-saves" });
    defer testing.allocator.free(root);
    var store = try Store.init(testing.allocator, root, .{});
    defer store.deinit();
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    var pool = try engine.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 1 });
    defer pool.deinit();
    try pool.startWorkers();
    const document: SaveDocument = .{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 1 }, .world_payload = "polled" };

    var save_job = try store.saveAsync(&pool, "manual", document);
    try testing.expectEqual(SaveProgress.queued, save_job.progress());
    try testing.expect(save_job.poll().? == .succeeded);
    try testing.expectEqual(@as(?SaveEvent, null), save_job.poll());
    try save_job.deinit();

    var coalescer = AutosaveCoalescer.init(testing.allocator, 1024);
    defer coalescer.deinit();
    try coalescer.offer("autosave", document);
    // The pump that submits the save does not run it; the next one does and reports the outcome.
    const submitted = (try coalescer.pump(&pool, &store)).?;
    try testing.expect(submitted == .progress and submitted.progress == .queued);
    try testing.expect((try coalescer.pump(&pool, &store)).? == .succeeded);
    try testing.expectEqual(@as(?SaveEvent, null), try coalescer.pump(&pool, &store));
}

test "load transaction preserves the active state when preparation fails" {
    const testing = std.testing;
    const State = struct {
        value: u32 = 10,
        fail: bool = false,
        allocator: std.mem.Allocator,

        fn prepare(ctx: *anyopaque, allocator: std.mem.Allocator, save: *const LoadedSave) anyerror!*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail) return error.SimulatedLoadPrepareFailure;
            if (save.world_payload.len != 4) return error.InvalidPreparedWorld;
            const next = try allocator.create(u32);
            next.* = std.mem.readInt(u32, save.world_payload[0..4], .little);
            return next;
        }

        fn commit(ctx: *anyopaque, prepared: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const next: *u32 = @ptrCast(@alignCast(prepared));
            self.value = next.*;
            self.allocator.destroy(next);
        }
    };

    var payload: [4]u8 = undefined;
    std.mem.writeInt(u32, &payload, 77, .little);
    const encoded = try encodeSave(testing.allocator, 1, .{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 1 }, .world_payload = &payload }, 1024);
    defer testing.allocator.free(encoded);
    var loaded = try decodeSave(testing.allocator, encoded, 1024);
    defer loaded.deinit();

    var state = State{ .allocator = testing.allocator };
    const hooks = LoadTransactionHooks{ .context = &state, .prepare_fn = State.prepare, .commit_fn = State.commit };
    state.fail = true;
    try testing.expectError(error.SimulatedLoadPrepareFailure, LoadTransaction.apply(testing.allocator, &loaded, hooks));
    try testing.expectEqual(@as(u32, 10), state.value);
    state.fail = false;
    try LoadTransaction.apply(testing.allocator, &loaded, hooks);
    try testing.expectEqual(@as(u32, 77), state.value);
}

test "save decoding rejects corruption, unsupported versions, and bounded-size violations" {
    const testing = std.testing;
    const document = SaveDocument{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 9 }, .world_payload = "payload" };
    const bytes = try encodeSave(testing.allocator, 3, document, 1024);
    defer testing.allocator.free(bytes);
    var decoded = try decodeSave(testing.allocator, bytes, 1024);
    defer decoded.deinit();
    try testing.expectEqual(@as(u64, 3), decoded.generation);

    const corrupted = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(corrupted);
    corrupted[corrupted.len - 9] ^= 0x40;
    try testing.expectError(error.SaveChecksumMismatch, decodeSave(testing.allocator, corrupted, 1024));

    var unsupported = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(unsupported);
    std.mem.writeInt(u32, unsupported[8..12], format_version + 1, .little);
    std.mem.writeInt(u64, unsupported[unsupported.len - checksum_size ..][0..checksum_size], hash(unsupported[0 .. unsupported.len - checksum_size]), .little);
    try testing.expectError(error.UnsupportedSaveVersion, decodeSave(testing.allocator, unsupported, 1024));
    const oversized: [2048]u8 = @splat(0);
    try testing.expectError(error.SaveSizeLimitExceeded, encodeSave(testing.allocator, 1, .{ .metadata = .{ .game_version = "1", .saved_at_unix_ms = 0 }, .world_payload = &oversized }, 1024));
}

test "user settings are reachable through the public persistence module" {
    const bytes = try user_settings.encode(std.testing.allocator, .{});
    defer std.testing.allocator.free(bytes);
    const settings = try user_settings.decode(std.testing.allocator, bytes);
    try std.testing.expectEqual(user_settings.CURRENT_VERSION, settings.version);
}
