//! Asynchronous reference requests (A05.3, core slice): a set of `AssetRef(T)` prepared on a `TaskPool`,
//! polled from the owner thread, and committed as leases.
//!
//! Lifecycle:
//! - `prepare` validates every URI before anything starts. A reference whose asset is already live takes its
//!   lease at once. Every other reference starts one `AssetRequest` (its load runs on the pool), except a
//!   duplicate of an earlier reference, which shares that earlier load.
//! - `poll` is called by the owner thread and never waits. It completes the loads that have finished, in
//!   reference order, and takes one lease per reference. A load that failed fails the request.
//! - The state is `ready` when every reference holds a lease and the readiness policy holds. `commit` then moves
//!   the leases into caller storage. The caller owns them afterwards and must adopt them into an entity scope or
//!   release them through the `LeaseTable`.
//! - `cancel` releases every lease the request took and cancels the loads still in flight. A failure does the same.
//!   Nothing taken by a failed or cancelled request remains retained.
//! - The request holds leases only while `pending` or `ready`. It must not outlive its `EntityAssetBindings` scope.
//!
//! Readiness policy (chosen in `prepare`):
//! - `.loaded`: every reference's asset is committed in the cache and its lease resolves to a typed payload of `T`.
//!   A lease cannot be acquired without that payload, so this is always true for a bound reference.
//! - `.cpu_ready`: additionally the asset's dependency closure is ready (`isLoadedWithDependencies`). The check
//!   runs when the last reference completes. A dependency that is not ready then fails the request with
//!   `error.DependencyNotReady`, because nothing in the current service finishes a dependency later.
//!
//! Thread safety: owner thread only. Loads run on the pool, but nothing from the request is touched on a worker.
//! `cancel` and `deinit` join the loads they cancel, which waits for cooperative cancellation to finish. Cancelling
//! while a load is running therefore may take as long as that loader takes to observe its token.
//!
//! Labels: a `#label` reference loads its base asset on the pool and resolves the label in `poll`, once the base is
//! committed. A label the loader does not produce fails the request with `SubAssetNotFound`. Two labels of one asset
//! share one load.
//!
//! Not covered: provider-resolved references (they need the owner thread and a registry, see `TemplateRequest`),
//! and dependency graphs declared by templates. Asynchronous template instancing is `template_request.TemplateRequest`.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets.zig");
const reference = @import("reference.zig");
const bindings = @import("bindings.zig");

const AssetRequest = assets.AssetRequest;
const AssetLease = reference.AssetLease;
const AssetRef = reference.AssetRef;
const EntityAssetBindings = bindings.EntityAssetBindings;

/// How complete a reference must be before the request is `ready`. See the module doc for the exact checks.
pub const ReferenceReadiness = enum {
    /// Committed in the cache, with a typed payload of the requested type.
    loaded,
    /// As `loaded`, and the asset's transitive dependencies are ready too.
    cpu_ready,
};

/// Lifecycle state of a `ReferenceRequest`. `pending` moves to `ready`, `failed` or `cancelled`, and `ready`
/// moves to `committed` or `cancelled`. The other states are final.
pub const ReferenceRequestState = enum {
    /// At least one reference has not completed. Only `poll` advances the state.
    pending,
    /// Every reference holds a lease and readiness holds. `commit` is allowed.
    ready,
    /// A load or lease failed, or readiness did not hold. `failure` names the error. Nothing is retained.
    failed,
    /// `cancel` was called, or an owner cancelled a load. Nothing is retained.
    cancelled,
    /// `commit` moved the leases to the caller. The request holds nothing.
    committed,
};

/// Errors that `ReferenceRequest.commit` reports. Load and lease errors are reported through `failure()`.
pub const ReferenceRequestError = error{
    /// `commit` was called unless the request is `ready`, or the output slice does not have one slot per reference.
    RequestNotReady,
};

/// Prepared set of `AssetRef(T)` values, resolved asynchronously. `T` is the payload type of every reference.
/// Heterogeneous slots still go through one `AssetTemplate` per instance; this request covers reference sets.
pub fn ReferenceRequest(comptime T: type) type {
    return struct {
        scope: *EntityAssetBindings,
        readiness: ReferenceReadiness,
        state_value: ReferenceRequestState = .pending,
        failure_value: ?anyerror = null,
        entries: std.ArrayList(Entry) = .empty,

        const Self = @This();

        /// One reference of the request. `lease` is `none` until the reference resolves. `load` is set while
        /// the reference waits for its own load. A duplicate reference has neither until its first occurrence resolves.
        const Entry = struct {
            uri: reference.FixedUri,
            lease: AssetLease(T) = AssetLease(T).none,
            load: ?AssetRequest = null,
        };

        /// Validates every reference, then starts the work they need. Already-live references are leased here.
        /// Every other reference starts one load on `pool`. Errors: `InvalidAssetUri`, `PathTraversalRejected`,
        /// `UriTooLong` for a bad reference (nothing started), `UnknownAsset`, `AssetTypeMismatch`, `ImporterNotFound`,
        /// `AssetSourceNotFound`, `AssetImportAlreadyPending`, `OutOfMemory`. On error every lease and load taken so far
        /// is released, so no retention remains.
        pub fn prepare(scope: *EntityAssetBindings, pool: *engine.TaskPool, refs: []const AssetRef(T), readiness: ReferenceReadiness) !Self {
            var self = Self{ .scope = scope, .readiness = readiness };
            errdefer self.deinit();

            for (refs) |ref| try ref.validate();
            try self.entries.ensureTotalCapacity(scope.allocator, refs.len);
            for (refs) |ref| {
                const uri = try reference.FixedUri.normalized(ref.uri);
                self.entries.appendAssumeCapacity(.{ .uri = uri });
            }

            for (self.entries.items, 0..) |*entry, index| {
                const text = entry.uri.text();
                if ((try scope.service.findByUri(text)) != null) {
                    entry.lease = try scope.leases.acquire(scope.service, scope.owner, refs[index]);
                    continue;
                }
                // A duplicate, or another label of an asset that an earlier reference loads, waits for that load.
                if (earlierLoads(self.entries.items[0..index], baseText(text))) continue;
                // Loads are whole assets, so a `#label` loads its base asset here and resolves the label in `poll`.
                const load = scope.service.requestLoad(pool, baseText(text)) catch |err| {
                    // The base asset is live but this label is not: resolve it synchronously, which reports a missing label.
                    if (err != error.AssetAlreadyLoaded) return err;
                    entry.lease = try scope.leases.acquire(scope.service, scope.owner, refs[index]);
                    continue;
                };
                entry.load = load;
            }
            return self;
        }

        /// Current state without side effects. Call `poll` to advance a pending request.
        pub fn state(self: *const Self) ReferenceRequestState {
            return self.state_value;
        }

        /// The error that failed the request, or `null` unless the state is `failed` or `cancelled` by a load.
        pub fn failure(self: *const Self) ?anyerror {
            return self.failure_value;
        }

        /// Number of references in the request.
        pub fn len(self: *const Self) usize {
            return self.entries.items.len;
        }

        /// Advances the request from the owner thread without waiting. Finished loads are completed in reference order,
        /// and each completed reference takes its lease. Returns the state after the pass. A finished or
        /// cancelled request is returned unchanged. When the task pool cannot run work in the background, each
        /// call runs one queued task itself; see `engine.TaskPool.pump`.
        pub fn poll(self: *Self) ReferenceRequestState {
            if (self.state_value != .pending) return self.state_value;
            const service = self.scope.service;

            for (self.entries.items) |*entry| {
                if (entry.load) |*load| if (load.pump()) break;
            }

            var waiting = false;
            for (self.entries.items) |*entry| {
                if (entry.lease.isBound()) continue;
                if (entry.load) |*load| {
                    if (load.state() == .loading) {
                        waiting = true;
                        continue;
                    }
                    const outcome = load.complete();
                    load.deinit();
                    entry.load = null;
                    _ = outcome catch |err| return self.fail(err);
                } else if ((service.findByUri(baseText(entry.uri.text())) catch |err| return self.fail(err)) == null) {
                    // A duplicate waits for the load of its base asset, which an earlier reference started and holds.
                    waiting = true;
                    continue;
                }
                entry.lease = self.scope.leases.acquire(service, self.scope.owner, AssetRef(T).init(entry.uri.text())) catch |err| return self.fail(err);
            }
            if (waiting) return .pending;

            if (self.readiness == .cpu_ready) {
                for (self.entries.items) |entry| {
                    if (!service.isLoadedWithDependencies(entry.lease.handle.raw)) return self.fail(error.DependencyNotReady);
                }
            }
            self.state_value = .ready;
            return .ready;
        }

        /// Moves the leases of a `ready` request into `out`, which needs one slot per reference in order. The request then
        /// holds nothing and the caller owns each lease: it must be adopted by an entity scope or released through the table.
        /// Errors: `RequestNotReady`.
        pub fn commit(self: *Self, out: []AssetLease(T)) ReferenceRequestError!void {
            if (self.state_value != .ready or out.len != self.entries.items.len) return error.RequestNotReady;
            for (self.entries.items, out) |*entry, *slot| {
                slot.* = entry.lease;
                entry.lease = AssetLease(T).none;
            }
            self.state_value = .committed;
        }

        /// Cancels a `pending` request and releases a `ready` one that was not committed. Every lease the request took is
        /// released, and every load still in flight is cancelled and joined. Returns `false` when the state is final.
        pub fn cancel(self: *Self) bool {
            if (self.state_value != .pending and self.state_value != .ready) return false;
            self.releaseHeld();
            self.state_value = .cancelled;
            return true;
        }

        /// Releases whatever the request still holds, cancelling loads in flight, and frees its storage. Safe in every state.
        pub fn deinit(self: *Self) void {
            self.releaseHeld();
            self.entries.deinit(self.scope.allocator);
            self.* = undefined;
        }

        /// Records `err` and releases everything the request holds. A cancelled load (`error.Canceled`) gives the
        /// `cancelled` state, and every other error gives `failed`. Returns the new state.
        fn fail(self: *Self, err: anyerror) ReferenceRequestState {
            self.failure_value = err;
            self.releaseHeld();
            self.state_value = if (err == error.Canceled) .cancelled else .failed;
            return self.state_value;
        }

        /// Cancels and joins the loads still held, and releases the leases still held. Entries are left empty of both.
        fn releaseHeld(self: *Self) void {
            for (self.entries.items) |*entry| {
                if (entry.load) |*load| {
                    load.deinit();
                    entry.load = null;
                }
                if (entry.lease.isBound()) {
                    // A stale token only fails to release what is already gone, so the error is not a leak.
                    self.scope.leases.releaseToken(self.scope.service, entry.lease.token) catch {};
                    entry.lease = AssetLease(T).none;
                }
            }
        }

        /// Whether an earlier reference holds a load of the base asset `base`.
        fn earlierLoads(earlier: []const Entry, base: []const u8) bool {
            for (earlier) |entry| {
                if (entry.load != null and std.mem.eql(u8, baseText(entry.uri.text()), base)) return true;
            }
            return false;
        }
    };
}

/// The normalized URI without its `#label`. Normalized text is `scheme://path[#label]`, so the base is a prefix.
/// Shared with `template_request.zig`, which loads and deduplicates by base asset the same way.
pub fn baseText(text: []const u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, text, '#')) |index| text[0..index] else text;
}
