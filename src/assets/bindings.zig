//! Entity-scoped asset leases and managed component writes (A05.2).
//!
//! Component fields hold `AssetLease(T)` values. `EntityAssetBindings` records which lease tokens each
//! entity owns and releases each of them exactly once: when the entity despawns (World despawn observer),
//! when a component holding it is replaced or removed through this scope, when `releaseEntity` is called,
//! or when the scope is torn down. Tokens already released or revoked are skipped, so an owner revocation
//! followed by a despawn is safe.
//!
//! Managed writes (`setComponent`, `patchComponent`, `removeComponent`, `cloneEntities`) follow one protocol:
//! - Prepare is fallible. It acquires a lease for every asset field that names a URI without a token (a
//!   pending field, such as one decoded from reflection), validates every other lease against the table, and
//!   reserves every allocation the commit needs. A failed prepare releases what it acquired and leaves the old
//!   component and its leases in place.
//! - Commit performs the World write, which is also fallible. If it fails, the old component and its leases
//!   remain and the prepared write stays pending until `abort`, which releases the leases it acquired. After a
//!   successful write the scope swaps its token list and releases the leases the new value dropped. That
//!   bookkeeping cannot fail.
//!
//! Failures can be explained per slot: the `*Report` methods and `BindingTable.report` fill a `BindingDiagnostic`
//! with the component, the field and the URI that failed. The diagnostic is optional; passing null changes nothing.
//!
//! Lifecycle hooks are deliberately not used for release: they are non-fallible and run before the write,
//! so a release from a hook could drop a lease whose write then fails.
//!
//! Not covered: a raw `World.set` or `World.remove` of a lease-holding component bypasses this protocol.
//! The scope then neither adopts the new leases nor drops the old ones before despawn, so route managed
//! writes through the scope.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets.zig");
const reference = @import("reference.zig");
const providers = @import("providers.zig");
const patch = engine.reflection.patch;

const AssetService = assets.AssetService;
const LeaseTable = reference.LeaseTable;
const LeaseToken = reference.LeaseToken;
const AssetLease = reference.AssetLease;
const AssetRef = reference.AssetRef;

/// Errors specific to managed writes. Lease errors (`InvalidLease`, `LeaseReleased`, `LeaseRevoked`,
/// `ReleasedAsset`) and World errors (`InvalidEntity`, `MutationDuringActiveQuery`, ...) pass through.
pub const BindingError = error{
    /// A new lease is already owned by this scope: by another component of the same entity, or twice in the same value.
    LeaseAlreadyBound,
    /// The prepared write was committed after the scope changed since it was prepared, or it was already
    /// committed or aborted.
    StalePreparedWrite,
    /// `patchComponent` was called for an entity that does not hold the component.
    ComponentNotFound,
};

/// Explanation of a failed instancing or managed write. The caller provides storage and the resolver fills it
/// only on failure: a successful call leaves it cleared. Passing null skips all of this.
///
/// Lifetime: `component` and `field` point at static storage (`@typeName` and comptime field names). `uri` is a
/// copy. `template` and `provider` borrow from the template or registry that produced the failure, so they are
/// valid while that object lives.
pub const BindingDiagnostic = struct {
    /// `@typeName` of the component being instanced or written.
    component: []const u8 = "",
    /// Name of the template being instanced. Empty for a managed write, which has no template.
    template: []const u8 = "",
    /// Component field of the failing slot, such as `mesh`. Empty when the failure is not tied to one field.
    field: []const u8 = "",
    /// Name of the provider the failing slot asked for, when the slot named one. Empty otherwise.
    provider: []const u8 = "",
    /// URI the failing slot referenced, copied and truncated to `reference.max_uri_bytes`. Empty when there was none.
    uri: reference.FixedUri = .{},
};

/// Records a failure in `report` when the caller asked for one. Overwrites every field, so a diagnostic
/// never mixes two failures.
pub fn noteSlot(
    report: ?*BindingDiagnostic,
    component: []const u8,
    template: []const u8,
    field: []const u8,
    uri: []const u8,
    provider: []const u8,
) void {
    const out = report orelse return;
    out.* = .{
        .component = component,
        .template = template,
        .field = field,
        .provider = provider,
        .uri = reference.FixedUri.truncated(uri),
    };
}

/// Clears `report` at the start of a managed write, so that a successful write leaves it empty.
fn beginReport(report: ?*BindingDiagnostic) void {
    if (report) |out| out.* = .{};
}

/// Names the component of a failed managed write when no slot has already been recorded for it.
fn failReport(comptime T: type, report: ?*BindingDiagnostic) void {
    if (report) |out| {
        if (out.component.len == 0) out.component = @typeName(T);
    }
}

/// Records the asset field of `value` that holds `token`, or only the component when no field holds it.
fn noteLeaseToken(comptime T: type, value: *const T, token: LeaseToken, report: ?*BindingDiagnostic) void {
    if (report == null) return;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
        if (comptime reference.isAssetLease(F)) {
            const lease: F = @field(value.*, field_name);
            if (lease.isBound() and std.meta.eql(lease.token, token)) {
                noteSlot(report, @typeName(T), "", field_name, lease.assetUri(), "");
                return;
            }
        }
    }
    noteSlot(report, @typeName(T), "", "", "", "");
}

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
    /// Entity bits mapped to the tokens that entity owns. Each slice is allocated by `allocator`, is never
    /// empty, and holds only tokens this scope adopted.
    entries: std.AutoHashMapUnmanaged(u64, []LeaseToken) = .empty,
    /// Upper bound on the tombstones that removals from `entries` left behind (see `putEntryAssumeCapacity`).
    entry_tombstones: usize = 0,
    observer: ?engine.World.DespawnObserverId = null,
    /// Incremented by every change to `entries`. A prepared write made under an older revision is rejected.
    revision: u64 = 0,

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

    /// Acquires a lease on `uri` for this scope's owner, typed as `T`. The lease is not adopted by any
    /// entity until it is written through `setComponent`, `prepareSet` or a template instance.
    /// Errors: `UnknownAsset`, `AssetTypeMismatch`, loader errors, `error.OutOfMemory`.
    pub fn bind(self: *EntityAssetBindings, comptime T: type, uri: []const u8) !AssetLease(T) {
        return self.leases.acquire(self.service, self.owner, AssetRef(T).init(uri));
    }

    /// Like `bind`, but resolves `uri` through `provider`. The provider's handle must be of type `T`.
    /// Errors: the provider's errors, `AssetTypeMismatch`, `UriTooLong`, `error.OutOfMemory`.
    pub fn bindVia(self: *EntityAssetBindings, comptime T: type, provider: providers.Provider, uri: []const u8) !AssetLease(T) {
        return self.leases.acquire(self.service, self.owner, providers.ProviderRef(T).init(provider, uri));
    }

    /// Like `bind`, but routes `uri` by its scheme: a registered provider named after the scheme resolves it, and any
    /// other URI uses default resolution (see `providers.RoutedRef`). `registry` may be `null`.
    /// Errors: those of `providers.RoutedRef.resolve`, plus `UriTooLong` and `error.OutOfMemory`.
    pub fn bindRouted(self: *EntityAssetBindings, comptime T: type, registry: ?*const providers.ProviderRegistry, uri: []const u8) !AssetLease(T) {
        return self.leases.acquire(self.service, self.owner, providers.RoutedRef(T).init(registry, uri));
    }

    /// Releases the leases owned by `entity` now. Returns how many were released; tokens that
    /// were already released or revoked are skipped without error.
    pub fn releaseEntity(self: *EntityAssetBindings, entity: engine.EntityHandle) usize {
        const removed = self.fetchRemoveEntry(entity.toU64()) orelse return 0;
        self.revision += 1;
        const released = releaseTokens(self.service, self.leases, removed.value);
        self.allocator.free(removed.value);
        return released;
    }

    /// Number of entities that currently own at least one scope entry.
    pub fn boundEntityCount(self: *const EntityAssetBindings) usize {
        return self.entries.count();
    }

    /// Number of tokens this scope currently owns for `entity`, including stale ones not yet despawned.
    /// Returns zero for entities the scope does not know.
    pub fn leaseCount(self: *const EntityAssetBindings, entity: engine.EntityHandle) usize {
        const tokens = self.entries.get(entity.toU64()) orelse return 0;
        return tokens.len;
    }

    /// Reserves room for one more entity entry. Must succeed before a template acquires leases,
    /// because `adopt` cannot fail.
    pub fn reserve(self: *EntityAssetBindings) !void {
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
    }

    /// Reserves room for `count` additional entity entries. Batch commits call this before spawning any entities so
    /// that lease adoption cannot allocate after their components have been written.
    pub fn reserveAdditional(self: *EntityAssetBindings, count: u32) !void {
        try self.entries.ensureUnusedCapacity(self.allocator, count);
    }

    /// Takes ownership of `tokens` for `entity`. Requires a prior successful `reserve`. The slice
    /// must be non-empty, must have been allocated with `allocator`, and `entity` must not be known yet.
    pub fn adopt(self: *EntityAssetBindings, entity: engine.EntityHandle, tokens: []LeaseToken) void {
        std.debug.assert(tokens.len > 0 and !self.entries.contains(entity.toU64()));
        self.putEntryAssumeCapacity(entity.toU64(), tokens);
        self.revision += 1;
    }

    /// Prepares `world.set(entity, T, value)` under the lease protocol. Every asset field of `value` that
    /// names a URI but holds no token is acquired here, so the stored component always holds live leases.
    /// Every other lease is validated against the table. Nothing observable changes until `commit`; the
    /// returned write must be committed or aborted, and `abort` releases any lease this call acquired.
    /// Errors: `InvalidEntity`, World mutation guards (`MutationDuringActiveQuery`, ...), `InvalidLease`,
    /// `LeaseReleased`, `LeaseRevoked`, `ReleasedAsset` for a lease that is not live, `LeaseAlreadyBound`,
    /// `UnknownAsset`, `AssetTypeMismatch`, loader errors and `UriTooLong` for a URI that is acquired,
    /// `error.OutOfMemory`.
    pub fn prepareSet(self: *EntityAssetBindings, entity: engine.EntityHandle, comptime T: type, value: T) !PreparedWrite(T) {
        return self.prepareSetReport(entity, T, value, null);
    }

    /// Like `prepareSet`. The report is cleared first; on failure it records the failing asset field and its URI.
    pub fn prepareSetReport(
        self: *EntityAssetBindings,
        entity: engine.EntityHandle,
        comptime T: type,
        value: T,
        report: ?*BindingDiagnostic,
    ) !PreparedWrite(T) {
        beginReport(report);
        errdefer failReport(T, report);
        return self.prepareSetChecked(entity, T, value, report);
    }

    fn prepareSetChecked(
        self: *EntityAssetBindings,
        entity: engine.EntityHandle,
        comptime T: type,
        value: T,
        report: ?*BindingDiagnostic,
    ) !PreparedWrite(T) {
        comptime requireStruct(T);
        try self.world.checkMutable();
        if (!self.world.isAlive(entity)) return error.InvalidEntity;

        var resolved = value;
        var acquired: [reference.leaseFieldCount(T)]LeaseToken = undefined;
        var acquired_len: usize = 0;
        // Until the write is returned, an acquisition is ours to release on any failure.
        errdefer _ = releaseTokens(self.service, self.leases, acquired[0..acquired_len]);
        try self.acquireUriLeases(T, &resolved, &acquired, &acquired_len, report);

        var fresh: [reference.leaseFieldCount(T)]LeaseToken = undefined;
        const fresh_count = collectTokens(T, &resolved, &fresh);
        for (fresh[0..fresh_count], 0..) |token, index| {
            self.leases.checkToken(self.service, token) catch |err| {
                noteLeaseToken(T, &resolved, token, report);
                return err;
            };
            if (containsToken(fresh[0..index], token)) {
                noteLeaseToken(T, &resolved, token, report);
                return error.LeaseAlreadyBound;
            }
        }

        var previous: [reference.leaseFieldCount(T)]LeaseToken = undefined;
        const previous_count = if (self.world.getConst(entity, T)) |old| collectTokens(T, old, &previous) else 0;
        var write = try self.planWrite(T, entity, resolved, previous[0..previous_count], fresh[0..fresh_count]);
        write.acquired = acquired;
        write.acquired_len = acquired_len;
        return write;
    }

    /// Acquires every asset field of `value` that names a URI without a token, and stores the lease in `value`.
    /// Each acquisition is appended to `acquired` so the caller can release it if the write is abandoned.
    /// Errors: the acquisition errors, with the failing field and URI in `report`.
    fn acquireUriLeases(
        self: *EntityAssetBindings,
        comptime T: type,
        value: *T,
        acquired: []LeaseToken,
        acquired_len: *usize,
        report: ?*BindingDiagnostic,
    ) !void {
        inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
            if (comptime reference.isAssetLease(F)) {
                const lease: *F = &@field(value.*, field_name);
                if (!lease.isBound() and lease.uri.len != 0) {
                    const bound = self.leases.acquire(self.service, self.owner, AssetRef(F.Asset).init(lease.assetUri())) catch |err| {
                        noteSlot(report, @typeName(T), "", field_name, lease.assetUri(), "");
                        return err;
                    };
                    acquired[acquired_len.*] = bound.token;
                    acquired_len.* += 1;
                    lease.* = bound;
                }
            }
        }
    }

    /// Prepares the removal of component `T` from `entity` under the lease protocol. Commit releases the
    /// leases this scope owned in that component. Errors: `InvalidEntity`, World mutation guards, `error.OutOfMemory`.
    pub fn prepareRemove(self: *EntityAssetBindings, entity: engine.EntityHandle, comptime T: type) !PreparedWrite(T) {
        comptime requireStruct(T);
        try self.world.checkMutable();
        if (!self.world.isAlive(entity)) return error.InvalidEntity;

        var previous: [reference.leaseFieldCount(T)]LeaseToken = undefined;
        const previous_count = if (self.world.getConst(entity, T)) |old| collectTokens(T, old, &previous) else 0;
        return self.planWrite(T, entity, null, previous[0..previous_count], &.{});
    }

    /// Replaces component `T` of `entity` with `value`. Leases in `value` are adopted; leases the old
    /// component owned and `value` does not keep are released exactly once. On any error nothing changes:
    /// the old component and its leases remain, and leases in `value` stay owned by the caller.
    /// Errors: those of `prepareSet`, `PreparedWrite.commit`, and `error.OutOfMemory`.
    pub fn setComponent(self: *EntityAssetBindings, entity: engine.EntityHandle, comptime T: type, value: T) !void {
        return self.setComponentReport(entity, T, value, null);
    }

    /// Like `setComponent`. The report is cleared first; on failure it records the failing asset field and its URI.
    pub fn setComponentReport(
        self: *EntityAssetBindings,
        entity: engine.EntityHandle,
        comptime T: type,
        value: T,
        report: ?*BindingDiagnostic,
    ) !void {
        beginReport(report);
        errdefer failReport(T, report);
        var write = try self.prepareSetChecked(entity, T, value, report);
        defer write.abort();
        _ = try write.commit();
    }

    /// Applies reflected `entries` to component `T` of `entity` as one managed transaction. Entries may set asset
    /// fields to new URIs: each changed field is acquired through the scope and the lease it replaces is released
    /// once the write commits, exactly as `setComponent` does. Fields whose URI is unchanged keep their lease.
    /// On error the component and its leases are unchanged, and `report` names the failing field when one failed.
    /// Errors: `ComponentNotFound`, the reflection errors of `patch.applyManaged` (`PropertyNotFound`,
    /// `ReadOnlyField`, `OutOfRange`, `TypeMismatch`, `AdapterRejected`, ...), and the errors of `setComponent`.
    pub fn patchComponent(
        self: *EntityAssetBindings,
        entity: engine.EntityHandle,
        comptime T: type,
        entries: []const patch.Entry,
        report: ?*BindingDiagnostic,
    ) !void {
        comptime requireStruct(T);
        beginReport(report);
        errdefer failReport(T, report);
        const current = self.world.getConst(entity, T) orelse return error.ComponentNotFound;
        var next = try patch.applyManaged(T, self.allocator, current.*, entries);
        inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
            if (comptime reference.isAssetLease(F)) {
                const old_lease: F = @field(current.*, field_name);
                const new_lease: F = @field(next, field_name);
                if (std.mem.eql(u8, old_lease.assetUri(), new_lease.assetUri())) {
                    @field(next, field_name) = old_lease;
                }
            }
        }
        // The report was cleared above. The write fills it for a slot failure, and `failReport` names the component otherwise.
        var write = try self.prepareSetChecked(entity, T, next, report);
        defer write.abort();
        _ = try write.commit();
    }

    /// Removes component `T` from `entity` and releases the scope's leases that it held. Returns whether the
    /// component was present. Errors: those of `prepareRemove`, `PreparedWrite.commit`.
    pub fn removeComponent(self: *EntityAssetBindings, entity: engine.EntityHandle, comptime T: type) !bool {
        var write = try self.prepareRemove(entity, T);
        defer write.abort();
        return write.commit();
    }

    /// Clones `plan.roots` (and descendants, as `World.cloneEntities` does) and gives every clone its own leases.
    ///
    /// `lease_types` is a tuple of component structs that hold `AssetLease` fields. Those components are cloned
    /// with every lease token cleared (the URIs are kept); each clone then retains each bound source lease once more, for the same
    /// owner, so a clone holds an independent lease that its own despawn releases. Other components follow
    /// `plan.components` exactly as in `World.cloneEntities`. A lease-holding component must not contain
    /// `EntityHandle` fields, because those are copied without remapping.
    ///
    /// Errors: `InvalidLease`, `LeaseReleased`, `LeaseRevoked`, `ReleasedAsset` when a source lease is not live,
    /// World clone errors (`UnclonableComponent`, `InvalidEntity`, ...), `error.OutOfMemory`,
    /// `error.RefCountOverflow`. On error every clone is despawned, every lease it took is released, and no
    /// entity or retention remains.
    pub fn cloneEntities(self: *EntityAssetBindings, plan: engine.EntityClonePlan, comptime lease_types: anytype) !engine.CloneResult {
        try self.world.checkMutable();
        const rules = try self.allocator.alloc(engine.ComponentRule, plan.components.len + lease_types.len);
        defer self.allocator.free(rules);
        @memcpy(rules[0..plan.components.len], plan.components);
        inline for (lease_types, 0..) |T, index| {
            comptime requireStruct(T);
            rules[plan.components.len + index] = engine.entity_clone.rule(T, resetLeasesClone(T));
        }
        var scoped = plan;
        scoped.components = rules;

        var result = try self.world.cloneEntities(self.allocator, scoped);
        errdefer self.discardClones(&result);
        try self.bindClones(&result, lease_types);
        return result;
    }

    /// Computes the prepared state of a write that changes the component from `previous` to `fresh`
    /// (`value` null for a removal). Allocates the next token list and the dropped list, and reserves the
    /// entry capacity that `installTokens` needs. Errors: `LeaseAlreadyBound`, `error.OutOfMemory`.
    fn planWrite(
        self: *EntityAssetBindings,
        comptime T: type,
        entity: engine.EntityHandle,
        value: ?T,
        previous: []const LeaseToken,
        fresh: []const LeaseToken,
    ) !PreparedWrite(T) {
        const held: []const LeaseToken = self.entries.get(entity.toU64()) orelse &.{};
        // A fresh lease that the old component did not hold must not already be owned by this scope, whether by
        // another component of this entity or by another entity. Two owners would release the same lease twice.
        for (fresh) |token| {
            if (!containsToken(previous, token) and self.ownsToken(token)) return error.LeaseAlreadyBound;
        }

        var dropped_count: usize = 0;
        for (held) |token| {
            if (dropsToken(previous, fresh, token)) dropped_count += 1;
        }
        var next_count: usize = held.len - dropped_count;
        for (fresh) |token| {
            if (!containsToken(previous, token)) next_count += 1;
        }

        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const dropped = try self.allocator.alloc(LeaseToken, dropped_count);
        errdefer self.allocator.free(dropped);
        const next: ?[]LeaseToken = if (next_count == 0) null else try self.allocator.alloc(LeaseToken, next_count);
        errdefer if (next) |tokens| self.allocator.free(tokens);

        var dropped_index: usize = 0;
        for (held) |token| {
            if (dropsToken(previous, fresh, token)) {
                dropped[dropped_index] = token;
                dropped_index += 1;
            }
        }
        if (next) |tokens| {
            var index: usize = 0;
            for (held) |token| {
                if (!dropsToken(previous, fresh, token)) {
                    tokens[index] = token;
                    index += 1;
                }
            }
            for (fresh) |token| {
                if (!containsToken(previous, token)) {
                    tokens[index] = token;
                    index += 1;
                }
            }
            std.debug.assert(index == tokens.len);
        }

        return .{
            .scope = self,
            .entity = entity,
            .value = value,
            .next = next,
            .dropped = dropped,
            .revision = self.revision,
            .pending = true,
        };
    }

    /// Whether any entity of this scope owns `token`. Linear in the number of owned tokens.
    fn ownsToken(self: *const EntityAssetBindings, token: LeaseToken) bool {
        var it = self.entries.valueIterator();
        while (it.next()) |tokens| {
            if (containsToken(tokens.*, token)) return true;
        }
        return false;
    }

    /// Removes `key` from `entries`, counting the tombstone the removal leaves.
    fn fetchRemoveEntry(self: *EntityAssetBindings, key: u64) ?std.AutoHashMapUnmanaged(u64, []LeaseToken).KV {
        const removed = self.entries.fetchRemove(key) orelse return null;
        self.entry_tombstones += 1;
        return removed;
    }

    /// Inserts into `entries`; the caller reserved the capacity. Entity keys carry a generation and are never reused,
    /// so despawn churn would turn every free slot of the map into a tombstone (Zig's map does not regrow to drop
    /// them), and each missed lookup, which every despawn in the World performs, would probe the whole table. The map
    /// is rehashed in place (no allocation) once tombstones reach half of the slots without a live entry. Iteration
    /// order is only used for whole-scope release and membership tests, so the rehash changes no result.
    fn putEntryAssumeCapacity(self: *EntityAssetBindings, key: u64, tokens: []LeaseToken) void {
        if (self.entry_tombstones != 0 and
            self.entry_tombstones * 2 >= self.entries.capacity() - self.entries.count())
        {
            self.entries.rehash(std.hash_map.AutoContext(u64){});
            self.entry_tombstones = 0;
        }
        self.entries.putAssumeCapacity(key, tokens);
    }

    /// Installs `tokens` as the token list of `entity`; `null` removes the entry. Infallible because
    /// `planWrite` reserved the map capacity, and the revision check rules out an interleaved change.
    fn installTokens(self: *EntityAssetBindings, entity: engine.EntityHandle, tokens: ?[]LeaseToken) void {
        const key = entity.toU64();
        if (tokens) |fresh_tokens| {
            if (self.entries.getPtr(key)) |slot| {
                self.allocator.free(slot.*);
                slot.* = fresh_tokens;
            } else {
                self.putEntryAssumeCapacity(key, fresh_tokens);
            }
        } else if (self.fetchRemoveEntry(key)) |removed| {
            self.allocator.free(removed.value);
        }
        self.revision += 1;
    }

    /// Validates the source leases of one clone, then records zero-filled slots for the clone. Each slot is
    /// filled by `bindClones` as leases are retained. Zero tokens are skipped on release, so a partly filled
    /// clone can still be discarded through the scope.
    fn bindClones(self: *EntityAssetBindings, result: *const engine.CloneResult, comptime lease_types: anytype) !void {
        var total: usize = 0;
        var holders: usize = 0;
        var pairs = result.remap.entries.iterator();
        while (pairs.next()) |pair| {
            const source = engine.EntityHandle.fromU64(pair.key_ptr.*);
            try self.validateSourceLeases(source, lease_types);
            const count = self.sourceLeaseCount(source, lease_types);
            total += count;
            if (count > 0) holders += 1;
        }

        try self.leases.reserve(total);
        const holder_count = std.math.cast(u32, holders) orelse return error.OutOfMemory;
        try self.entries.ensureUnusedCapacity(self.allocator, holder_count);
        pairs = result.remap.entries.iterator();
        while (pairs.next()) |pair| {
            const source = engine.EntityHandle.fromU64(pair.key_ptr.*);
            const clone = pair.value_ptr.*;
            const count = self.sourceLeaseCount(source, lease_types);
            if (count == 0) continue;
            const slots = try self.allocator.alloc(LeaseToken, count);
            @memset(slots, LeaseToken{});
            self.putEntryAssumeCapacity(clone.toU64(), slots);
        }
        self.revision += 1;

        pairs = result.remap.entries.iterator();
        while (pairs.next()) |pair| {
            const source = engine.EntityHandle.fromU64(pair.key_ptr.*);
            const clone = pair.value_ptr.*;
            const slots = self.entries.get(clone.toU64()) orelse continue;
            var index: usize = 0;
            inline for (lease_types) |T| {
                if (self.world.getConst(source, T)) |source_value| {
                    const copy = source_value.*;
                    const target = self.world.get(clone, T).?;
                    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
                        if (comptime reference.isAssetLease(F)) {
                            const lease: F = @field(copy, field_name);
                            if (lease.isBound()) {
                                const retained = try self.leases.cloneRetained(self.service, lease);
                                @field(target.*, field_name) = retained;
                                slots[index] = retained.token;
                                index += 1;
                            }
                        }
                    }
                }
            }
            std.debug.assert(index == slots.len);
        }
        self.revision += 1;
    }

    /// Checks that every bound lease of `source` in `lease_types` is live. Does not change anything.
    fn validateSourceLeases(self: *const EntityAssetBindings, source: engine.EntityHandle, comptime lease_types: anytype) !void {
        inline for (lease_types) |T| {
            if (self.world.getConst(source, T)) |value| {
                inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
                    if (comptime reference.isAssetLease(F)) {
                        const lease: F = @field(value.*, field_name);
                        if (lease.isBound()) try self.leases.checkToken(self.service, lease.token);
                    }
                }
            }
        }
    }

    /// Number of bound lease fields of `source` across `lease_types`.
    fn sourceLeaseCount(self: *const EntityAssetBindings, source: engine.EntityHandle, comptime lease_types: anytype) usize {
        var count: usize = 0;
        inline for (lease_types) |T| {
            if (self.world.getConst(source, T)) |value| {
                inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
                    if (comptime reference.isAssetLease(F)) {
                        const lease: F = @field(value.*, field_name);
                        if (lease.isBound()) count += 1;
                    }
                }
            }
        }
        return count;
    }

    /// Undoes a clone that did not commit: releases the leases recorded for each clone, despawns the clone
    /// and frees the remap. Never fails.
    fn discardClones(self: *EntityAssetBindings, result: *engine.CloneResult) void {
        var clones = result.remap.entries.valueIterator();
        while (clones.next()) |clone| {
            _ = self.releaseEntity(clone.*);
            _ = self.world.despawn(clone.*) catch false;
        }
        result.deinit(self.allocator);
    }

    fn onDespawn(user_data: ?*anyopaque, entity: engine.EntityHandle) void {
        const self: *EntityAssetBindings = @ptrCast(@alignCast(user_data.?));
        _ = self.releaseEntity(entity);
    }
};

/// A managed component write between `prepareSet`/`prepareRemove` and its commit. It holds scope-allocated
/// storage until it is committed or aborted. Owner thread only; it must not outlive its scope.
///
/// Pattern: `var write = try scope.prepareSet(entity, T, value); defer write.abort(); _ = try write.commit();`
pub fn PreparedWrite(comptime T: type) type {
    return struct {
        scope: *EntityAssetBindings,
        entity: engine.EntityHandle,
        /// New component value, or `null` for a removal.
        value: ?T,
        /// Tokens the entity owns after the commit, or `null` when it owns none. Allocated by the scope.
        next: ?[]LeaseToken,
        /// Scope-owned tokens that the commit releases. Allocated by the scope.
        dropped: []LeaseToken,
        /// Scope revision observed when the write was prepared.
        revision: u64,
        pending: bool,
        /// Leases that the prepare acquired for pending URI fields. A successful commit adopts them; an
        /// abandoned write releases them in `abort`.
        acquired: [reference.leaseFieldCount(T)]LeaseToken = undefined,
        acquired_len: usize = 0,

        const Self = @This();

        /// Performs the World write, then installs the new token list and releases the dropped leases.
        /// Returns `true` when the World changed: always for a set, and whether the component was present for a removal.
        /// Errors: `BindingError.StalePreparedWrite`, and World errors such as `InvalidEntity` or
        /// `MutationDuringActiveQuery`. On error the scope's bookkeeping is unchanged, the old lease is still
        /// held, and the write stays pending, so the caller may retry or `abort`. A World error raised after
        /// a partial write is the World's own guarantee, not the scope's.
        pub fn commit(self: *Self) !bool {
            if (!self.pending or self.scope.revision != self.revision) return error.StalePreparedWrite;
            const scope = self.scope;
            const changed = if (self.value) |value| blk: {
                try scope.world.set(self.entity, T, value);
                break :blk true;
            } else try scope.world.remove(self.entity, T);

            scope.installTokens(self.entity, self.next);
            self.next = null;
            self.acquired_len = 0; // Adopted by the scope through `installTokens`, so `abort` must not release them.
            _ = releaseTokens(scope.service, scope.leases, self.dropped);
            scope.allocator.free(self.dropped);
            self.pending = false;
            return changed;
        }

        /// Discards a pending write, releases the leases its prepare acquired, and frees its storage. Idempotent,
        /// and a no-op after a successful commit.
        pub fn abort(self: *Self) void {
            if (!self.pending) return;
            self.pending = false;
            _ = releaseTokens(self.scope.service, self.scope.leases, self.acquired[0..self.acquired_len]);
            self.acquired_len = 0;
            if (self.next) |tokens| self.scope.allocator.free(tokens);
            self.scope.allocator.free(self.dropped);
        }
    };
}

/// Releases each token, skipping stale ones. Returns the number actually released.
pub fn releaseTokens(service: *AssetService, leases: *LeaseTable, tokens: []const LeaseToken) usize {
    var released: usize = 0;
    for (tokens) |token| {
        leases.releaseToken(service, token) catch continue;
        released += 1;
    }
    return released;
}

/// Whether `tokens` contains `token` (same table, serial and owner).
fn containsToken(tokens: []const LeaseToken, token: LeaseToken) bool {
    for (tokens) |entry| {
        if (std.meta.eql(entry, token)) return true;
    }
    return false;
}

/// Whether a write that changes a component from `previous` to `fresh` drops `token`: the old value held
/// it and the new value does not keep it.
fn dropsToken(previous: []const LeaseToken, fresh: []const LeaseToken, token: LeaseToken) bool {
    return containsToken(previous, token) and !containsToken(fresh, token);
}

/// Writes the bound lease tokens of `value` into `out` and returns how many were written. `out` must have
/// room for `reference.leaseFieldCount(T)` tokens.
fn collectTokens(comptime T: type, value: *const T, out: []LeaseToken) usize {
    var count: usize = 0;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
        if (comptime reference.isAssetLease(F)) {
            const lease: F = @field(value.*, field_name);
            if (lease.isBound()) {
                out[count] = lease.token;
                count += 1;
            }
        }
    }
    return count;
}

/// Clone rule for a lease-holding component: copies the bytes and clears every lease token, keeping the URI.
/// The scope retains the clone's leases afterwards (see `EntityAssetBindings.cloneEntities`).
fn resetLeasesClone(comptime T: type) engine.ComponentClone {
    return .{ .custom = struct {
        fn clone(ctx: *engine.entity_clone.CustomCloneContext) anyerror!void {
            var value: T = undefined;
            @memcpy(std.mem.asBytes(&value), ctx.source);
            inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |field_name, F| {
                if (comptime reference.isAssetLease(F)) @field(value, field_name) = @field(value, field_name).unbound();
            }
            @memcpy(ctx.dest, std.mem.asBytes(&value));
        }
    }.clone };
}

fn requireStruct(comptime T: type) void {
    if (@typeInfo(T) != .@"struct") @compileError("managed components must be structs, found " ++ @typeName(T));
}
