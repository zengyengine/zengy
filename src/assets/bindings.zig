//! Entity-scoped asset leases (A05.2, core slice).
//!
//! Component fields hold `AssetLease(T)` values. `EntityAssetBindings` records which lease tokens
//! each entity owns and releases them exactly once: when the entity despawns (World despawn
//! observer), when `releaseEntity` is called, or when the scope is torn down. Tokens already
//! released or revoked are skipped, so an owner revocation followed by a despawn is safe.
//!
//! Not covered here: replacing or removing a component value by hand does not release its lease.
//! Callers that overwrite an `AssetLease(T)` field must release the old token first.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets.zig");
const reference = @import("reference.zig");

const AssetService = assets.AssetService;
const LeaseTable = reference.LeaseTable;
const LeaseToken = reference.LeaseToken;
const AssetLease = reference.AssetLease;
const AssetRef = reference.AssetRef;

/// Scope that ties leases to the entities that hold them, for one owner.
///
/// Lifetime: `init` returns a value that must not move before `attach`. `attach` registers a
/// World despawn observer that points at this value, so `deinit` must run before the value
/// moves or dies and before the World is deinitialized. The `service`, `leases` and `world`
/// pointers must outlive the scope.
pub const EntityAssetBindings = struct {
    allocator: std.mem.Allocator,
    world: *engine.World,
    service: *AssetService,
    leases: *LeaseTable,
    /// Owner id passed to `LeaseTable.acquire` for every lease this scope creates.
    owner: u64,
    /// Entity bits mapped to the tokens that entity owns. Each slice is allocated by `allocator`.
    entries: std.AutoHashMapUnmanaged(u64, []LeaseToken) = .empty,
    observer: ?engine.World.DespawnObserverId = null,

    /// Creates an unattached scope. Call `attach` once the value is at its final address.
    pub fn init(
        allocator: std.mem.Allocator,
        world: *engine.World,
        service: *AssetService,
        leases: *LeaseTable,
        owner: u64,
    ) EntityAssetBindings {
        return .{
            .allocator = allocator,
            .world = world,
            .service = service,
            .leases = leases,
            .owner = owner,
        };
    }

    /// Registers the despawn observer. Idempotent. Errors: whatever
    /// `World.addDespawnObserver` returns, such as `error.MutationDuringActiveQuery`.
    pub fn attach(self: *EntityAssetBindings) !void {
        if (self.observer != null) return;
        self.observer = try self.world.addDespawnObserver(onDespawn, self);
    }

    /// Detaches the observer and releases every lease still held by a live entity. After this
    /// call the scope holds nothing and the value must not be used again.
    pub fn deinit(self: *EntityAssetBindings) void {
        if (self.observer) |id| {
            _ = self.world.removeDespawnObserver(id);
            self.observer = null;
        }
        var it = self.entries.valueIterator();
        while (it.next()) |tokens| {
            _ = releaseTokens(self.service, self.leases, tokens.*);
            self.allocator.free(tokens.*);
        }
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Acquires a lease on `uri` for this scope's owner, typed as `T`.
    /// Errors: `UnknownAsset`, `AssetTypeMismatch`, loader errors, `error.OutOfMemory`.
    pub fn bind(self: *EntityAssetBindings, comptime T: type, uri: []const u8) !AssetLease(T) {
        return self.leases.acquire(self.service, self.owner, AssetRef(T).init(uri));
    }

    /// Releases the leases owned by `entity` now. Returns how many were released; tokens that
    /// were already released or revoked are skipped without error.
    pub fn releaseEntity(self: *EntityAssetBindings, entity: engine.EntityHandle) usize {
        const removed = self.entries.fetchRemove(entity.toU64()) orelse return 0;
        const released = releaseTokens(self.service, self.leases, removed.value);
        self.allocator.free(removed.value);
        return released;
    }

    /// Number of entities that currently own at least one scope entry.
    pub fn boundEntityCount(self: *const EntityAssetBindings) usize {
        return self.entries.count();
    }

    /// Reserves room for one more entity entry. Must succeed before a template acquires leases,
    /// because `adopt` cannot fail.
    pub fn reserve(self: *EntityAssetBindings) !void {
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
    }

    /// Takes ownership of `tokens` for `entity`. Requires a prior successful `reserve`. The slice
    /// must have been allocated with `allocator`.
    pub fn adopt(self: *EntityAssetBindings, entity: engine.EntityHandle, tokens: []LeaseToken) void {
        std.debug.assert(!self.entries.contains(entity.toU64()));
        self.entries.putAssumeCapacity(entity.toU64(), tokens);
    }

    fn onDespawn(user_data: ?*anyopaque, entity: engine.EntityHandle) void {
        const self: *EntityAssetBindings = @ptrCast(@alignCast(user_data.?));
        _ = self.releaseEntity(entity);
    }
};

/// Releases each token, skipping stale ones. Returns the number actually released.
pub fn releaseTokens(service: *AssetService, leases: *LeaseTable, tokens: []const LeaseToken) usize {
    var released: usize = 0;
    for (tokens) |token| {
        leases.releaseToken(service, token) catch continue;
        released += 1;
    }
    return released;
}
