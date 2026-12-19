//! Typed asset references, retained leases and owner-scoped revocation (A05.1).
//!
//! Three concepts are kept apart on purpose:
//! - `AssetRef(T)`: a persistable URI plus the expected asset type. It is a plain value that
//!   borrows its URI; the owner of that string must keep it alive.
//! - `TypedAssetHandle(T)` (see `types.zig`): a volatile identity validated by generation.
//!   It stops resolving as soon as its asset is unloaded.
//! - `AssetLease(T)`: explicit retention issued by a `LeaseTable`. Zig has no destructors, so the
//!   holder must call `LeaseTable.release` or the owner must be revoked. A lease value may be
//!   copied: release is validated by a token kept in the table, so a copy cannot release twice.
//!   A lease also stores the normalized URI it names (`FixedUri`), which is the only part a reflected
//!   value shows. Its reflection adapter never exposes the token or the handle.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets.zig");
const types = @import("types.zig");
const sources = @import("sources.zig");

const AssetService = assets.AssetService;
const AssetHandle = types.AssetHandle;
const TypedAssetHandle = types.TypedAssetHandle;

/// Largest normalized URI, in bytes, that a lease or a diagnostic stores. Longer URIs are rejected, never truncated.
pub const max_uri_bytes: usize = 96;

/// Scratch space for URI normalization. It is larger than `max_uri_bytes` because normalization also allocates
/// its segment list, and a URI whose normalized form fits must not fail for lack of that scratch space.
const normalize_scratch_bytes: usize = 4096;

/// Fixed storage for a normalized asset URI. A component can hold it without an allocator or a borrowed slice,
/// and copying the value copies the URI. The zero value is the empty URI.
pub const FixedUri = struct {
    bytes: [max_uri_bytes]u8 = @splat(0),
    len: u8 = 0,

    /// Normalizes `uri` (default `project` scheme, lowercase scheme, cleaned path) into fixed storage.
    /// Errors: `UriTooLong` when the normalized form exceeds `max_uri_bytes`, `InvalidAssetUri` for a malformed URI,
    /// `PathTraversalRejected` for a `..` above the root. Allocates nothing.
    pub fn normalized(uri: []const u8) error{ UriTooLong, InvalidAssetUri, PathTraversalRejected }!FixedUri {
        var scratch: [normalize_scratch_bytes]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&scratch);
        const canonical = sources.AssetUri.normalize(fba.allocator(), uri) catch |err| return switch (err) {
            error.OutOfMemory => error.UriTooLong,
            error.InvalidAssetUri => error.InvalidAssetUri,
            error.PathTraversalRejected => error.PathTraversalRejected,
        };
        if (canonical.len > max_uri_bytes) return error.UriTooLong;
        var out: FixedUri = .{ .len = @intCast(canonical.len) };
        @memcpy(out.bytes[0..canonical.len], canonical);
        return out;
    }

    /// Copies as much of `uri` as fits, without normalizing it. Used for diagnostics, which must describe the
    /// URI the caller wrote even when that URI is invalid.
    pub fn truncated(uri: []const u8) FixedUri {
        const len = @min(uri.len, max_uri_bytes);
        var out: FixedUri = .{ .len = @intCast(len) };
        @memcpy(out.bytes[0..len], uri[0..len]);
        return out;
    }

    /// The stored URI text. Borrowed from `self`, so it is valid only while the value is.
    pub fn text(self: *const FixedUri) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Errors reported by reference resolution, handle validation and lease bookkeeping.
/// Loader errors pass through unchanged, except that not-found failures become `UnknownAsset`.
pub const ReferenceError = error{
    /// The URI names no asset that a loaded cache entry or a registered source can provide.
    UnknownAsset,
    /// The base asset loaded, but its loader produced no sub-asset under the URI's `#label`. Nothing was acquired.
    SubAssetNotFound,
    /// The normalized URI does not fit the fixed lease storage (`max_uri_bytes`). Nothing was acquired.
    UriTooLong,
    /// The handle belongs to an asset that is no longer loaded (generation mismatch).
    ReleasedAsset,
    /// The asset is loaded but has no typed payload, or its payload is not of the requested type.
    AssetTypeMismatch,
    /// The token is not live: it was already released, or it was never issued by this table.
    LeaseReleased,
    /// The token is not live and its owner was revoked at or after the token was issued. A token
    /// released before that revocation also reports this, because the table keeps no per-token history.
    LeaseRevoked,
    /// The lease is the `none` value, or it was issued by a different `LeaseTable`.
    InvalidLease,
};

/// Validates `handle` for an asset of type `T`. Returns `ReleasedAsset` for a stale handle and
/// `AssetTypeMismatch` when the live asset has no `T` payload. Does not retain anything.
pub fn validateHandle(comptime T: type, service: *const AssetService, handle: AssetHandle) ReferenceError!TypedAssetHandle(T) {
    const name = service.typedName(handle) orelse {
        if (service.getLoadState(handle) == null) return error.ReleasedAsset;
        return error.AssetTypeMismatch;
    };
    if (!std.mem.eql(u8, name, @typeName(T))) return error.AssetTypeMismatch;
    return .{ .raw = handle };
}

/// Persistable reference to an asset of type `T`, addressed by URI.
///
/// The `uri` slice is borrowed. Templates copy the normalized URI; components store an
/// `AssetLease(T)` instead of a reference.
pub fn AssetRef(comptime T: type) type {
    return struct {
        /// Asset URI as written by the author (`scheme://path#label`). Normalized on resolution.
        uri: []const u8,

        /// Asset type this reference expects.
        pub const Asset = T;
        /// Type name compared against the typed payload stored by the service.
        pub const type_name = @typeName(T);

        const Self = @This();

        /// Wraps `uri` without copying it.
        pub fn init(uri: []const u8) Self {
            return .{ .uri = uri };
        }

        /// Checks URI syntax only (scheme, path, label). Errors: `error.InvalidAssetUri`.
        pub fn validate(self: Self) error{InvalidAssetUri}!void {
            _ = try sources.AssetUri.parse(self.uri);
        }

        /// Returns the loaded asset for this URI without loading anything.
        /// Errors: `UnknownAsset` (not loaded), `AssetTypeMismatch`, normalization errors.
        pub fn lookup(self: Self, service: *const AssetService) !TypedAssetHandle(T) {
            const handle = (try service.findByUri(self.uri)) orelse return error.UnknownAsset;
            return validateHandle(T, service, handle);
        }

        /// Resolves the URI, loading it through the service if needed. Retains nothing: the
        /// result stays volatile until a `LeaseTable` acquires it.
        /// Errors: `UnknownAsset` (no source or no such file), `SubAssetNotFound` (the base asset loads but its loader
        /// produced no sub-asset under the `#label`, so the label is reported rather than hidden), `AssetTypeMismatch`,
        /// loader errors.
        pub fn resolve(self: Self, service: *AssetService) !TypedAssetHandle(T) {
            const handle = service.loadUri(self.uri) catch |err| return switch (err) {
                error.AssetNotFound, error.AssetSourceNotFound => error.UnknownAsset,
                else => err,
            };
            return validateHandle(T, service, handle);
        }
    };
}

/// Validation token carried by an `AssetLease`. Plain data: copying it retains nothing.
pub const LeaseToken = struct {
    /// Identity of the issuing `LeaseTable`.
    table: u64 = 0,
    /// Serial unique within the table. `0` marks the `none` token.
    serial: u64 = 0,
    /// Owner the lease was acquired for.
    owner: u64 = 0,
};

/// Retained reference to an asset of type `T`, issued by a `LeaseTable`.
///
/// Holding a lease keeps the asset's retain count above zero, so `AssetService.unload` refuses
/// to remove it. Release through the table that issued it. The zero value is `none`.
///
/// A lease value is a component field with two parts: the URI it names (persisted and reflected) and the
/// runtime token and handle (never persisted). A value whose URI is set but whose token is unbound is pending:
/// a managed write through `EntityAssetBindings` acquires it, and nothing else retains it.
pub fn AssetLease(comptime T: type) type {
    return struct {
        /// Asset type held by this lease.
        pub const Asset = T;

        /// Validation token; `serial == 0` means no lease.
        token: LeaseToken = .{},
        /// Handle retained by the lease. It becomes stale if the asset is force-unloaded.
        handle: TypedAssetHandle(T) = .{ .raw = .{ .index = 0, .generation = 0 } },
        /// Normalized URI of the asset this lease names. `LeaseTable.acquire` sets it and `cloneRetained` keeps it.
        /// Empty for `none`.
        uri: FixedUri = .{},

        const Self = @This();

        /// Unbound lease value, suitable as a component or template default.
        pub const none: Self = .{};

        /// Returns `true` when this value was issued by a table. It may still be stale or released.
        pub fn isBound(self: Self) bool {
            return self.token.serial != 0;
        }

        /// Returns the typed payload while the retained asset is still loaded, otherwise `null`.
        pub fn get(self: Self, service: *const AssetService) ?*const T {
            return service.getTyped(T, self.handle.raw);
        }

        /// The normalized URI this lease names, or the empty string for `none`. Borrowed from `self`.
        pub fn assetUri(self: *const Self) []const u8 {
            return self.uri.text();
        }

        /// Copy of this value with the runtime token and handle cleared and the URI kept. The result is pending.
        pub fn unbound(self: Self) Self {
            return .{ .uri = self.uri };
        }

        /// Reflection adapter. A lease reflects as its URI string, which is `""` for `none`, and never shows the
        /// token or the handle. Decoding yields a pending lease (see the type doc), so reflection never retains an
        /// asset by itself. The type is managed, so the raw patch APIs refuse components that hold it.
        pub const reflection_adapter = struct {
            /// Marks this adapter as managed (see `engine.reflection.native.containsManaged`).
            pub const managed = true;

            /// Encodes the URI as a string. Errors: `error.OutOfMemory`.
            pub fn encode(allocator: std.mem.Allocator, value: Self) std.mem.Allocator.Error!engine.ReflectValue {
                return .{ .string = try allocator.dupe(u8, value.uri.text()) };
            }

            /// Decodes a string into a pending lease. `""` decodes to `none`. A string that is not a valid, normalized
            /// URI of at most `max_uri_bytes` is rejected with `AdapterRejected`. Errors: `TypeMismatch`, `AdapterRejected`.
            pub fn decode(value: *const engine.ReflectValue) error{ TypeMismatch, AdapterRejected }!Self {
                const text = switch (value.*) {
                    .string => |s| s,
                    else => return error.TypeMismatch,
                };
                if (text.len == 0) return .none;
                const uri = FixedUri.normalized(text) catch return error.AdapterRejected;
                return .{ .uri = uri };
            }
        };
    };
}

/// Returns `true` when `F` is an `AssetLease(U)` for some `U`. Used by component reflection in the
/// binding, template and clone paths, so it accepts only the exact generated lease type.
pub fn isAssetLease(comptime F: type) bool {
    if (@typeInfo(F) != .@"struct") return false;
    if (!@hasDecl(F, "Asset")) return false;
    if (@TypeOf(F.Asset) != type) return false;
    return F == AssetLease(F.Asset);
}

/// Number of `AssetLease` fields declared by component struct `T`. Zero for other types.
pub fn leaseFieldCount(comptime T: type) usize {
    comptime {
        if (@typeInfo(T) != .@"struct") return 0;
        var count: usize = 0;
        for (@typeInfo(T).@"struct".field_types) |F| {
            if (isAssetLease(F)) count += 1;
        }
        return count;
    }
}

/// Retention ledger for asset leases. Each live lease holds exactly one `AssetService.retain`
/// on its handle. Owners are plain `u64` ids chosen by the module or package that acquires.
///
/// The table must outlive every lease it issued, and it must be used with the same
/// `AssetService` for its whole life. Not thread-safe; use it from the owner thread.
pub const LeaseTable = struct {
    allocator: std.mem.Allocator,
    id: u64,
    next_serial: u64 = 1,
    live: std.AutoHashMapUnmanaged(u64, Live) = .empty,
    /// Highest revoked serial per owner. A token of that owner at or below it, which is no longer
    /// live, reports `LeaseRevoked` instead of `LeaseReleased`.
    revoked_through: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// Leases removed from `live` since the table was last empty or rehashed (see `forgetLive`).
    removed_since_empty: usize = 0,

    const Live = struct {
        owner: u64,
        handle: AssetHandle,
    };

    var next_table_id = std.atomic.Value(u64).init(1);

    /// Creates an empty table. Allocates nothing until the first lease is acquired.
    pub fn init(allocator: std.mem.Allocator) LeaseTable {
        return .{
            .allocator = allocator,
            .id = next_table_id.fetchAdd(1, .monotonic),
        };
    }

    /// Releases every lease still live and frees the table. Returns how many leases were still
    /// held, so teardown can assert zero leaked retentions. Does not unload any asset.
    pub fn deinit(self: *LeaseTable, service: *AssetService) usize {
        const leaked = self.live.count();
        var it = self.live.valueIterator();
        while (it.next()) |entry| service.release(entry.handle);
        self.live.deinit(self.allocator);
        self.revoked_through.deinit(self.allocator);
        self.* = undefined;
        return leaked;
    }

    /// Number of leases currently live in this table.
    pub fn liveCount(self: *const LeaseTable) usize {
        return self.live.count();
    }

    /// Returns `true` when `token` is still live in this table.
    pub fn isLive(self: *const LeaseTable, token: LeaseToken) bool {
        if (token.serial == 0 or token.table != self.id) return false;
        const entry = self.live.get(token.serial) orelse return false;
        return entry.owner == token.owner;
    }

    /// Validates `token` without changing anything. Returns normally when the lease is live and its
    /// asset is still loaded. Errors match what `releaseToken` would report before it changes state:
    /// `InvalidLease`, `LeaseReleased`, `LeaseRevoked`, `ReleasedAsset`.
    pub fn checkToken(self: *const LeaseTable, service: *const AssetService, token: LeaseToken) ReferenceError!void {
        if (token.serial == 0 or token.table != self.id) return error.InvalidLease;
        const entry = self.live.get(token.serial) orelse return self.staleError(token);
        if (entry.owner != token.owner) return error.InvalidLease;
        if (service.getLoadState(entry.handle) == null) return error.ReleasedAsset;
    }

    /// Reserves room for `additional` more live leases, so that later `cloneRetained` calls cannot fail
    /// on table storage. Errors: `error.OutOfMemory`.
    pub fn reserve(self: *LeaseTable, additional: usize) !void {
        const count = std.math.cast(u32, additional) orelse return error.OutOfMemory;
        try self.live.ensureUnusedCapacity(self.allocator, count);
    }

    /// Issues a second, independent lease on the asset held by `lease`, for the same owner, and
    /// retains the asset once more. Each lease must then be released exactly once. Returns a value of
    /// the same type as `lease`. Errors: the `checkToken` errors, `error.OutOfMemory`,
    /// `error.RefCountOverflow`, `error.InvalidAssetHandle`. Nothing is retained when an error is returned.
    pub fn cloneRetained(self: *LeaseTable, service: *AssetService, lease: anytype) !@TypeOf(lease) {
        comptime {
            if (!isAssetLease(@TypeOf(lease))) {
                @compileError("LeaseTable.cloneRetained expects an AssetLease(T), found " ++ @typeName(@TypeOf(lease)));
            }
        }
        try self.checkToken(service, lease.token);
        try self.live.ensureUnusedCapacity(self.allocator, 1);
        try service.retain(lease.handle.raw);

        const serial = self.next_serial;
        self.next_serial += 1;
        self.putLiveAssumeCapacity(serial, .{ .owner = lease.token.owner, .handle = lease.handle.raw });
        return .{
            .token = .{ .table = self.id, .serial = serial, .owner = lease.token.owner },
            .handle = lease.handle,
            .uri = lease.uri,
        };
    }

    /// Resolves `ref` (loading it when needed), retains it on `service` for `owner`, and records
    /// the lease. `ref` is an `AssetRef(T)` or any value with an `Asset` type, a `uri` slice and a
    /// `resolve(service)` method that returns `TypedAssetHandle(T)`, such as `providers.ProviderRef(T)`.
    /// The lease stores the normalized URI. Errors: `UnknownAsset`, `AssetTypeMismatch`, loader errors,
    /// `UriTooLong`, `InvalidAssetUri`, `PathTraversalRejected`, `error.OutOfMemory`.
    /// The URI is normalized and the storage reserved before anything is loaded or retained, so a failure
    /// leaves no retention behind.
    pub fn acquire(self: *LeaseTable, service: *AssetService, owner: u64, ref: anytype) !AssetLease(@TypeOf(ref).Asset) {
        comptime {
            if (!@hasDecl(@TypeOf(ref), "Asset")) {
                @compileError("LeaseTable.acquire expects an AssetRef(T), found " ++ @typeName(@TypeOf(ref)));
            }
        }
        const canonical = try FixedUri.normalized(ref.uri);
        const handle = try ref.resolve(service);
        try self.live.ensureUnusedCapacity(self.allocator, 1);
        try service.retain(handle.raw);

        const serial = self.next_serial;
        self.next_serial += 1;
        self.putLiveAssumeCapacity(serial, .{ .owner = owner, .handle = handle.raw });
        return .{
            .token = .{ .table = self.id, .serial = serial, .owner = owner },
            .handle = handle,
            .uri = canonical,
        };
    }

    /// Releases the lease held in `lease`. See `releaseToken`.
    pub fn release(self: *LeaseTable, service: *AssetService, lease: anytype) ReferenceError!void {
        return self.releaseToken(service, lease.token);
    }

    /// Releases the lease identified by `token`. The lease record is removed even when the
    /// asset was force-unloaded, in which case `error.ReleasedAsset` reports it.
    /// Errors: `InvalidLease` (none, or another table), `LeaseReleased` (double release),
    /// `LeaseRevoked` (owner revoked), `ReleasedAsset` (asset force-unloaded while leased).
    pub fn releaseToken(self: *LeaseTable, service: *AssetService, token: LeaseToken) ReferenceError!void {
        if (token.serial == 0 or token.table != self.id) return error.InvalidLease;
        const entry = self.live.get(token.serial) orelse return self.staleError(token);
        if (entry.owner != token.owner) return error.InvalidLease;
        self.forgetLive(token.serial);

        if (service.getLoadState(entry.handle) == null) return error.ReleasedAsset;
        service.release(entry.handle);
    }

    /// Releases every live lease of `owner`, as when a module unloads. Later tokens of that owner
    /// report `LeaseRevoked`; the owner may still acquire new leases afterwards.
    /// When `unload_unreferenced` is true, each asset whose retain count drops to zero is also
    /// unloaded. Assets with other retained holders are kept. Returns the number of leases released.
    /// Errors: `error.OutOfMemory`, in which case nothing is released.
    pub fn revokeOwner(self: *LeaseTable, service: *AssetService, owner: u64, unload_unreferenced: bool) !usize {
        try self.revoked_through.put(self.allocator, owner, self.next_serial - 1);

        var released: usize = 0;
        // Restart the scan after each removal: removing during iteration is not allowed.
        while (true) {
            var found_serial: u64 = 0;
            var found_handle: AssetHandle = undefined;
            var it = self.live.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.owner == owner) {
                    found_serial = entry.key_ptr.*;
                    found_handle = entry.value_ptr.handle;
                    break;
                }
            }
            if (found_serial == 0) break;

            self.forgetLive(found_serial);
            service.release(found_handle);
            released += 1;
            if (unload_unreferenced and service.refCount(found_handle) == 0) {
                _ = service.unload(found_handle) catch false;
            }
        }
        return released;
    }

    /// Removes `serial` from `live`. Serials are never reused, and Zig's hash map leaves a tombstone per removal
    /// without regrowing, so acquire/release churn would end with no free slot left and every acquire probing the
    /// whole table. Once the table is empty and tombstones fill half of it, its metadata is reset; an empty map has
    /// no entry whose position or iteration order could change, and later inserts land in the same slots.
    fn forgetLive(self: *LeaseTable, serial: u64) void {
        if (!self.live.remove(serial)) return;
        self.removed_since_empty += 1;
        if (self.live.count() == 0 and self.removed_since_empty * 2 >= self.live.capacity()) {
            self.live.clearRetainingCapacity();
            self.removed_since_empty = 0;
        }
    }

    /// Inserts into `live`; the caller reserved the capacity. A table that never empties would otherwise keep every
    /// tombstone `forgetLive` leaves, until no free slot remains and each acquire probes the whole table. Before an
    /// insert, the map is rehashed in place (no allocation) once tombstones reach half of the slots without a live
    /// entry. The rehash changes the order in which `revokeOwner` and `deinit` visit leases; that order was already
    /// unspecified and changes whenever the map grows.
    fn putLiveAssumeCapacity(self: *LeaseTable, serial: u64, entry: Live) void {
        if (self.removed_since_empty != 0 and
            self.removed_since_empty * 2 >= self.live.capacity() - self.live.count())
        {
            self.live.rehash(std.hash_map.AutoContext(u64){});
            self.removed_since_empty = 0;
        }
        self.live.putAssumeCapacity(serial, entry);
    }

    fn staleError(self: *const LeaseTable, token: LeaseToken) ReferenceError {
        if (self.revoked_through.get(token.owner)) |watermark| {
            if (token.serial <= watermark) return error.LeaseRevoked;
        }
        return error.LeaseReleased;
    }
};
