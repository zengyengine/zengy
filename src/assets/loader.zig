//! Asset Load Context, Sub-Assets & Import Settings (`src/assets/loader.zig`).
//!
//! Provides:
//! - `AssetLoaderVTable` & `AssetLoaderDescriptor`: extensible loader pipeline.
//! - `AssetLoadContext`: persistent + arena allocators, relative URI resolution,
//!   dependency loading, sub-asset registration, import settings, and diagnostics.
//! - `LoaderRegistry`: priority-resolved extension lookup with per-owner cleanup.

const std = @import("std");
const types = @import("types.zig");
const sources = @import("sources.zig");

pub const AssetHandle = types.AssetHandle;
pub const TypedAssetHandle = types.TypedAssetHandle;

/// Diagnostic message emitted during asset loading.
pub const AssetDiagnostic = struct {
    pub const Severity = enum { info, warning, err };

    severity: Severity,
    message: []const u8,
};

/// Virtual table implemented by asset loaders.
pub const AssetLoaderVTable = struct {
    load: *const fn (context: *AssetLoadContext, source: []const u8) anyerror!void,
    /// When true and the source can read ranges, `loadUri` does not allocate the whole file.
    /// `load` then receives an empty slice and reads through `AssetLoadContext.readSourceRange`.
    /// Older loaders leave this false and still receive the whole file.
    streams: bool = false,
};

/// Registration descriptor for an extension-matched asset loader.
/// `version` is part of the cook cache key: bump it whenever the loader's output changes for the same input.
pub const AssetLoaderDescriptor = struct {
    id: []const u8,
    extension: []const u8,
    priority: u32 = 100,
    version: u32 = 1,
    owner_id: u64 = 0,
    vtable: *const AssetLoaderVTable,
    context: ?*anyopaque = null,
};

/// Registry of `AssetLoaderDescriptor` entries with priority resolution and per-owner cleanup.
pub const LoaderRegistry = struct {
    allocator: std.mem.Allocator,
    loaders: std.ArrayList(AssetLoaderDescriptor) = .empty,

    pub fn init(allocator: std.mem.Allocator) LoaderRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LoaderRegistry) void {
        for (self.loaders.items) |ldr| {
            self.allocator.free(ldr.id);
            self.allocator.free(ldr.extension);
        }
        self.loaders.deinit(self.allocator);
    }

    /// Registers a loader for a file extension (e.g. `.gltf`, `.png`, `.mat`).
    pub fn registerLoader(self: *LoaderRegistry, desc: AssetLoaderDescriptor) !void {
        const id_copy = try self.allocator.dupe(u8, desc.id);
        errdefer self.allocator.free(id_copy);
        const ext_copy = try self.allocator.dupe(u8, desc.extension);
        errdefer self.allocator.free(ext_copy);

        try self.loaders.append(self.allocator, .{
            .id = id_copy,
            .extension = ext_copy,
            .priority = desc.priority,
            .version = desc.version,
            .owner_id = desc.owner_id,
            .vtable = desc.vtable,
            .context = desc.context,
        });
    }

    /// Unregisters all loaders owned by `owner_id`.
    pub fn unregisterLoadersByOwner(self: *LoaderRegistry, owner_id: u64) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.loaders.items.len) {
            if (self.loaders.items[i].owner_id == owner_id) {
                const ldr = self.loaders.orderedRemove(i);
                self.allocator.free(ldr.id);
                self.allocator.free(ldr.extension);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    /// Selects the highest-priority loader matching `uri`'s extension (ignoring `#label`).
    pub fn resolveLoader(self: *const LoaderRegistry, uri: []const u8) ?AssetLoaderDescriptor {
        const base = if (std.mem.indexOfScalar(u8, uri, '#')) |idx| uri[0..idx] else uri;
        var best: ?AssetLoaderDescriptor = null;
        for (self.loaders.items) |ldr| {
            if (base.len >= ldr.extension.len and
                std.ascii.eqlIgnoreCase(base[base.len - ldr.extension.len ..], ldr.extension))
            {
                if (best == null or ldr.priority > best.?.priority) {
                    best = ldr;
                }
            }
        }
        return best;
    }
};

/// Mapping from a temporary staged sub-asset handle to its committed `AssetHandle`.
pub const HandleRemapEntry = struct {
    staged: AssetHandle,
    committed: AssetHandle,
};

/// Lookup table passed to `AssetLoadContext.on_commit_remap` during commit so loaders
/// can patch temporary sub-asset handles stored inside typed payloads.
pub const HandleRemapTable = struct {
    entries: []const HandleRemapEntry,

    /// Returns the committed `AssetHandle` for `staged_handle`, or `staged_handle` if not found.
    pub fn remap(self: HandleRemapTable, staged_handle: AssetHandle) AssetHandle {
        for (self.entries) |entry| {
            if (std.meta.eql(entry.staged, staged_handle)) return entry.committed;
        }
        return staged_handle;
    }
};

/// Callback invoked during commit after all staged sub-assets have been assigned final handles.
pub const OnCommitRemapFn = *const fn (
    user_data: ?*anyopaque,
    primary_typed_value: ?*anyopaque,
    remap_table: HandleRemapTable,
) anyerror!void;

/// Context passed to `AssetLoaderVTable.load`, providing dependency loading, sub-asset
/// staging, import settings lookup, diagnostics, and transactional rollback on failure.
pub const AssetLoadContext = struct {
    pub const HostVTable = struct {
        load_uri: *const fn (host: *anyopaque, uri: []const u8) anyerror!AssetHandle,
        has_typed: *const fn (host: *anyopaque, handle: AssetHandle, type_id: u64, type_name: []const u8) bool,
        stage_sub_asset_bytes: *const fn (host: *anyopaque, sub_uri: []const u8, kind: []const u8, bytes: []const u8) anyerror!AssetHandle,
        stage_sub_asset_typed: *const fn (
            host: *anyopaque,
            sub_uri: []const u8,
            kind: []const u8,
            value: *anyopaque,
            type_id: u64,
            type_name: []const u8,
            decode_fn: ?*const fn (std.mem.Allocator, []const u8) anyerror!*anyopaque,
            destroy_fn: *const fn (std.mem.Allocator, *anyopaque) void,
        ) anyerror!AssetHandle,
        rollback_sub_asset: *const fn (host: *anyopaque, handle: AssetHandle) void,
        get_bytes: *const fn (host: *anyopaque, handle: AssetHandle) ?[]const u8,
    };

    uri: []const u8,
    scheme: []const u8,
    path: []const u8,
    allocator: std.mem.Allocator,
    temp_allocator: std.mem.Allocator,
    loader_context: ?*anyopaque = null,
    settings_ptr: ?*const anyopaque = null,
    settings_type_id: u64 = 0,
    settings_type_name: ?[]const u8 = null,
    host_ptr: *anyopaque,
    host_vtable: *const HostVTable,
    /// Source of the file being loaded. Set for both whole-file and streaming loads.
    source: ?sources.AssetSourceDescriptor = null,
    /// Byte length of that file. Zero when the length is unknown.
    source_len: u64 = 0,
    /// When set, `readSourceRange` hashes the bytes the loader actually requested.
    source_hasher: ?*std.hash.Wyhash = null,
    /// Revision captured on the first ranged read. A later read that sees a different revision fails.
    source_revision: ?u64 = null,
    /// True after the first ranged read recorded `source_revision`.
    source_revision_armed: bool = false,

    primary_kind: ?[]u8 = null,
    primary_bytes: ?[]u8 = null,
    primary_typed_value: ?*anyopaque = null,
    primary_typed_type_id: u64 = 0,
    primary_typed_name: ?[]const u8 = null,
    primary_typed_decode: ?*const fn (std.mem.Allocator, []const u8) anyerror!*anyopaque = null,
    primary_typed_destroy: ?*const fn (std.mem.Allocator, *anyopaque) void = null,
    on_commit_remap: ?OnCommitRemapFn = null,
    on_commit_user_data: ?*anyopaque = null,

    staged_dependencies: std.ArrayList(AssetHandle) = .empty,
    staged_sub_assets: std.ArrayList(AssetHandle) = .empty,
    diagnostics: std.ArrayList(AssetDiagnostic) = .empty,

    /// Resolves `rel_path` relative to `self.path`'s directory into `out_buf`.
    /// Rejects `..` traversal past the root of the scheme.
    pub fn resolveRelativePath(self: *const AssetLoadContext, rel_path: []const u8, out_buf: []u8) ![]const u8 {
        if (rel_path.len == 0) return error.InvalidAssetPath;
        if (rel_path[0] == '/' or rel_path[0] == '\\') return error.PathTraversalRejected;

        var segments: [64][]const u8 = undefined;
        var count: usize = 0;

        // Seed with parent directory segments of `self.path`
        if (std.mem.lastIndexOfScalar(u8, self.path, '/')) |slash| {
            var it = std.mem.splitScalar(u8, self.path[0..slash], '/');
            while (it.next()) |seg| {
                if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
                if (count >= segments.len) return error.PathTooDeep;
                segments[count] = seg;
                count += 1;
            }
        }

        // Apply `rel_path` segments
        var start: usize = 0;
        var i: usize = 0;
        while (i <= rel_path.len) : (i += 1) {
            if (i == rel_path.len or rel_path[i] == '/' or rel_path[i] == '\\') {
                const seg = rel_path[start..i];
                start = i + 1;
                if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
                if (std.mem.eql(u8, seg, "..")) {
                    if (count == 0) return error.PathTraversalRejected;
                    count -= 1;
                } else {
                    if (count >= segments.len) return error.PathTooDeep;
                    segments[count] = seg;
                    count += 1;
                }
            }
        }

        if (count == 0) return error.InvalidAssetPath;

        var total_len: usize = count - 1;
        for (segments[0..count]) |seg| total_len += seg.len;
        if (total_len > out_buf.len) return error.BufferTooSmall;

        var cursor: usize = 0;
        for (segments[0..count], 0..) |seg, idx| {
            if (idx > 0) {
                out_buf[cursor] = '/';
                cursor += 1;
            }
            @memcpy(out_buf[cursor .. cursor + seg.len], seg);
            cursor += seg.len;
        }
        return out_buf[0..cursor];
    }

    /// Resolves `rel_path` relative to `self.uri` and returns an owned `"scheme://path"` string.
    /// If `rel_path` already contains `"://"`, returns a duplicate of `rel_path`.
    pub fn resolveRelativeUri(self: *const AssetLoadContext, allocator: std.mem.Allocator, rel_path: []const u8) ![]u8 {
        if (std.mem.indexOf(u8, rel_path, "://") != null) {
            _ = try sources.AssetUri.parse(rel_path);
            return allocator.dupe(u8, rel_path);
        }
        var buf: [1024]u8 = undefined;
        const resolved_path = try self.resolveRelativePath(rel_path, &buf);
        return std.fmt.allocPrint(allocator, "{s}://{s}", .{ self.scheme, resolved_path });
    }

    /// Reads `[offset, offset + dest.len)` from the file being loaded.
    /// A streaming loader uses this instead of the `source` slice passed to `load`.
    /// The first read records the source revision. A later read whose revision differs fails with
    /// `error.SourceRevisionChanged` so a load does not assemble bytes from two versions of the file.
    /// Errors: `RangeUnsupported` when no source was attached, `SourceRevisionChanged`, plus the source's range errors.
    pub fn readSourceRange(self: *AssetLoadContext, offset: u64, dest: []u8) !void {
        const source = self.source orelse return error.RangeUnsupported;
        if (source.vtable.revision) |revision_fn| {
            const now = revision_fn(source.context, self.path);
            if (!self.source_revision_armed) {
                self.source_revision = now;
                self.source_revision_armed = true;
            } else if (now != self.source_revision) {
                return error.SourceRevisionChanged;
            }
        }
        try sources.readRange(source, self.allocator, self.path, offset, dest, null, null);
        if (self.source_hasher) |hasher| hasher.update(dest);
    }

    /// Loads `dep_uri` through the host `AssetService` and records it as a dependency of this asset.
    pub fn loadDependency(self: *AssetLoadContext, dep_uri: []const u8) !AssetHandle {
        const handle = try self.host_vtable.load_uri(self.host_ptr, dep_uri);
        for (self.staged_dependencies.items) |existing| {
            if (std.meta.eql(existing, handle)) return handle;
        }
        try self.staged_dependencies.append(self.allocator, handle);
        return handle;
    }

    /// Returns the raw payload bytes of a loaded dependency `handle`, or `null` if unavailable.
    pub fn getDependencyBytes(self: *const AssetLoadContext, handle: AssetHandle) ?[]const u8 {
        return self.host_vtable.get_bytes(self.host_ptr, handle);
    }

    /// Loads `dep_uri` as a typed dependency `T` and records it as a dependency of this asset.
    pub fn loadTypedDependency(self: *AssetLoadContext, comptime T: type, dep_uri: []const u8) !TypedAssetHandle(T) {
        const handle = try self.loadDependency(dep_uri);
        const type_id = std.hash.Wyhash.hash(0, @typeName(T));
        if (!self.host_vtable.has_typed(self.host_ptr, handle, type_id, @typeName(T))) {
            return error.AssetTypeMismatch;
        }
        return .{ .raw = handle };
    }

    /// Stages a raw byte sub-asset under `<uri>#<label>`. Rolled back automatically if `load` fails.
    pub fn addSubAsset(self: *AssetLoadContext, label: []const u8, kind: []const u8, bytes: []const u8) !AssetHandle {
        if (label.len == 0) return error.InvalidSubAssetLabel;
        try self.staged_sub_assets.ensureUnusedCapacity(self.allocator, 1);
        const sub_uri = try std.fmt.allocPrint(self.temp_allocator, "{s}#{s}", .{ self.uri, label });
        const handle = try self.host_vtable.stage_sub_asset_bytes(self.host_ptr, sub_uri, kind, bytes);
        self.staged_sub_assets.appendAssumeCapacity(handle);
        return handle;
    }

    /// Stages a pre-allocated typed sub-asset under `<uri>#<label>`. Takes ownership of `value_ptr`
    /// (allocated with `self.allocator`) and rolls back automatically if `load` fails.
    pub fn addTypedSubAsset(
        self: *AssetLoadContext,
        comptime T: type,
        label: []const u8,
        kind: []const u8,
        value_ptr: *T,
        decode_fn: ?*const fn (std.mem.Allocator, []const u8) anyerror!*anyopaque,
        destroy_fn: *const fn (std.mem.Allocator, *anyopaque) void,
    ) !TypedAssetHandle(T) {
        if (label.len == 0) return error.InvalidSubAssetLabel;
        // Reserve capacity before transferring ownership of `value_ptr` to the host so
        // `addTypedSubAssetValue`'s `errdefer destroy(ptr)` can never double-free with rollback.
        try self.staged_sub_assets.ensureUnusedCapacity(self.allocator, 1);
        const sub_uri = try std.fmt.allocPrint(self.temp_allocator, "{s}#{s}", .{ self.uri, label });
        const type_id = std.hash.Wyhash.hash(0, @typeName(T));
        const handle = try self.host_vtable.stage_sub_asset_typed(
            self.host_ptr,
            sub_uri,
            kind,
            @ptrCast(value_ptr),
            type_id,
            @typeName(T),
            decode_fn,
            destroy_fn,
        );
        self.staged_sub_assets.appendAssumeCapacity(handle);
        return .{ .raw = handle };
    }

    /// Stages a typed sub-asset by value under `<uri>#<label>`. Rolled back automatically if `load` fails.
    pub fn addTypedSubAssetValue(
        self: *AssetLoadContext,
        comptime T: type,
        label: []const u8,
        kind: []const u8,
        value: T,
    ) !TypedAssetHandle(T) {
        const ptr = try self.allocator.create(T);
        ptr.* = value;
        errdefer self.allocator.destroy(ptr);
        return self.addTypedSubAsset(T, label, kind, ptr, null, defaultDestroyErased(T));
    }

    /// Sets the primary asset's typed payload.
    pub fn setPrimaryTyped(self: *AssetLoadContext, comptime T: type, kind: []const u8, value: T) !void {
        const kind_copy = try self.allocator.dupe(u8, kind);
        errdefer self.allocator.free(kind_copy);

        const ptr = try self.allocator.create(T);
        ptr.* = value;
        errdefer self.allocator.destroy(ptr);

        if (self.primary_kind) |old_kind| self.allocator.free(old_kind);
        if (self.primary_typed_value) |old_val| self.primary_typed_destroy.?(self.allocator, old_val);

        self.primary_kind = kind_copy;
        self.primary_typed_value = @ptrCast(ptr);
        self.primary_typed_type_id = std.hash.Wyhash.hash(0, @typeName(T));
        self.primary_typed_name = @typeName(T);
        self.primary_typed_decode = null;
        self.primary_typed_destroy = defaultDestroyErased(T);
    }

    /// Sets the primary asset's raw byte payload.
    pub fn setPrimaryBytes(self: *AssetLoadContext, kind: []const u8, bytes: []const u8) !void {
        const kind_copy = try self.allocator.dupe(u8, kind);
        errdefer self.allocator.free(kind_copy);
        const bytes_copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(bytes_copy);

        if (self.primary_kind) |old_kind| self.allocator.free(old_kind);
        if (self.primary_bytes) |old_bytes| self.allocator.free(old_bytes);

        self.primary_kind = kind_copy;
        self.primary_bytes = bytes_copy;
    }

    /// Registers a callback invoked during commit to remap temporary staged sub-asset handles
    /// stored in the primary typed payload to their final committed `AssetHandle`s.
    ///
    /// `user_data` MUST outlive `load()` until commit completes — never allocate `user_data` from
    /// `temp_allocator`, which is freed as soon as `load()` returns (use `self.allocator`,
    /// `loader_context`, or static storage instead).
    /// The `HandleRemapTable` passed to `callback` covers all staged sub-assets of this asset.
    pub fn setOnCommitRemap(self: *AssetLoadContext, callback: OnCommitRemapFn, user_data: ?*anyopaque) void {
        self.on_commit_remap = callback;
        self.on_commit_user_data = user_data;
    }

    /// Returns the typed import settings passed to `loadWithSettings`, or `null` if absent/mismatched.
    pub fn getImportSettings(self: *const AssetLoadContext, comptime T: type) ?*const T {
        const ptr = self.settings_ptr orelse return null;
        if (self.settings_type_id != std.hash.Wyhash.hash(0, @typeName(T))) return null;
        const name = self.settings_type_name orelse return null;
        if (!std.mem.eql(u8, name, @typeName(T))) return null;
        return @ptrCast(@alignCast(ptr));
    }

    /// Appends a diagnostic message to this load context.
    pub fn addDiagnostic(self: *AssetLoadContext, severity: AssetDiagnostic.Severity, message: []const u8) !void {
        const msg_copy = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(msg_copy);
        try self.diagnostics.append(self.allocator, .{
            .severity = severity,
            .message = msg_copy,
        });
    }

    /// Rolls back all staged sub-assets and frees any uncommitted primary/diagnostic buffers.
    pub fn rollback(self: *AssetLoadContext) void {
        var i: usize = self.staged_sub_assets.items.len;
        while (i > 0) {
            i -= 1;
            self.host_vtable.rollback_sub_asset(self.host_ptr, self.staged_sub_assets.items[i]);
        }
        self.staged_sub_assets.deinit(self.allocator);
        self.staged_dependencies.deinit(self.allocator);

        if (self.primary_kind) |k| self.allocator.free(k);
        if (self.primary_bytes) |b| self.allocator.free(b);
        if (self.primary_typed_value) |v| {
            if (self.primary_typed_destroy) |destroy| destroy(self.allocator, v);
        }
        for (self.diagnostics.items) |d| self.allocator.free(d.message);
        self.diagnostics.deinit(self.allocator);
    }

    /// Releases container lists after a successful commit has transferred ownership of payloads.
    pub fn finishCommit(self: *AssetLoadContext) void {
        self.staged_sub_assets.deinit(self.allocator);
        self.staged_dependencies.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
    }
};

fn defaultDestroyErased(comptime T: type) *const fn (std.mem.Allocator, *anyopaque) void {
    const Adapter = struct {
        fn destroyErased(allocator: std.mem.Allocator, ptr: *anyopaque) void {
            const typed: *T = @ptrCast(@alignCast(ptr));
            if (@typeInfo(T) == .@"struct" and @hasDecl(T, "deinit")) {
                const deinit_fn = @field(T, "deinit");
                const params = @typeInfo(@TypeOf(deinit_fn)).@"fn".param_types;
                if (params.len == 2) {
                    typed.deinit(allocator);
                } else if (params.len == 1) {
                    typed.deinit();
                }
            }
            allocator.destroy(typed);
        }
    };
    return Adapter.destroyErased;
}
