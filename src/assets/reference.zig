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

const std = @import("std");
const assets = @import("assets.zig");
const types = @import("types.zig");
const sources = @import("sources.zig");

const AssetService = assets.AssetService;
const AssetHandle = types.AssetHandle;
const TypedAssetHandle = types.TypedAssetHandle;

/// Errors reported by reference resolution, handle validation and lease bookkeeping.
/// Loader errors pass through unchanged, except that not-found failures become `UnknownAsset`.
pub const ReferenceError = error{
    /// The URI names no asset that a loaded cache entry or a registered source can provide.
    UnknownAsset,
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
        /// Errors: `UnknownAsset` (no source or no such path), `AssetTypeMismatch`, loader errors.
        pub fn resolve(self: Self, service: *AssetService) !TypedAssetHandle(T) {
            const handle = service.loadUri(self.uri) catch |err| return switch (err) {
                error.AssetNotFound, error.AssetSourceNotFound, error.SubAssetNotFound => error.UnknownAsset,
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
pub fn AssetLease(comptime T: type) type {
    return struct {
        /// Asset type held by this lease.
        pub const Asset = T;

        /// Validation token; `serial == 0` means no lease.
        token: LeaseToken = .{},
        /// Handle retained by the lease. It becomes stale if the asset is force-unloaded.
        handle: TypedAssetHandle(T) = .{ .raw = .{ .index = 0, .generation = 0 } },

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
        self.live.putAssumeCapacity(serial, .{ .owner = lease.token.owner, .handle = lease.handle.raw });
        return .{
            .token = .{ .table = self.id, .serial = serial, .owner = lease.token.owner },
            .handle = lease.handle,
        };
    }

    /// Resolves `ref` (loading it when needed), retains it on `service` for `owner`, and records
    /// the lease. `ref` must be an `AssetRef(T)`.
    /// Errors: `UnknownAsset`, `AssetTypeMismatch`, loader errors, `error.OutOfMemory`.
    /// Storage is reserved before the retain, so a failure leaves no retention behind.
    pub fn acquire(self: *LeaseTable, service: *AssetService, owner: u64, ref: anytype) !AssetLease(@TypeOf(ref).Asset) {
        comptime {
            if (!@hasDecl(@TypeOf(ref), "Asset")) {
                @compileError("LeaseTable.acquire expects an AssetRef(T), found " ++ @typeName(@TypeOf(ref)));
            }
        }
        const handle = try ref.resolve(service);
        try self.live.ensureUnusedCapacity(self.allocator, 1);
        try service.retain(handle.raw);

        const serial = self.next_serial;
        self.next_serial += 1;
        self.live.putAssumeCapacity(serial, .{ .owner = owner, .handle = handle.raw });
        return .{
            .token = .{ .table = self.id, .serial = serial, .owner = owner },
            .handle = handle,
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
        _ = self.live.remove(token.serial);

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

            _ = self.live.remove(found_serial);
            service.release(found_handle);
            released += 1;
            if (unload_unreferenced and service.refCount(found_handle) == 0) {
                _ = service.unload(found_handle) catch false;
            }
        }
        return released;
    }

    fn staleError(self: *const LeaseTable, token: LeaseToken) ReferenceError {
        if (self.revoked_through.get(token.owner)) |watermark| {
            if (token.serial <= watermark) return error.LeaseRevoked;
        }
        return error.LeaseReleased;
    }
};
