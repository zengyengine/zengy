//! Asynchronous asset template instancing (A05.3): the asset slots of an `AssetTemplate(T)` are prepared as one
//! request, polled from the owner thread, and committed only when every slot holds a lease.
//!
//! Lifecycle (`TemplateRequestState`, the same vocabulary as `ReferenceRequestState`):
//! - `prepare` resolves each slot to its canonical URI and its provider, with the same rules as synchronous
//!   instancing, and validates everything before work starts. Each default slot whose asset is not live starts one load
//!   on the pool, and a slot whose base asset an earlier slot already loads waits for that load. Nothing is acquired.
//!   A failed prepare cancels the loads it started and releases what it took, so nothing remains retained.
//! - `poll` is called by the owner thread and never waits for a load. It completes the finished loads, acquires each
//!   default slot through `LeaseTable.acquire`, and resolves each provider slot through its provider on this thread,
//!   because providers use the `AssetService`. The state is `ready` when every bound slot holds a lease and the
//!   readiness policy holds. A failed slot makes the request `failed` and releases every lease it holds.
//! - `commitSpawn` creates the entity and `commitTo` replaces the component of an existing entity. Both require `ready`
//!   and move the leases into the entity scope, so the request then holds nothing. A commit that fails leaves the request
//!   `ready` with its leases still held, so it can be retried or cancelled, and an existing entity keeps its old
//!   component and leases. `commitTo` reports the failing slot in `BindingTable.report` when one was given.
//! - `cancel` releases every lease held and cancels the loads still in flight. `deinit` does the same.
//!
//! Ownership: the request borrows the scope and the registry, and the template's name and the report must outlive it.
//! The registry must stay registered while the request is open, because a provider slot keeps its provider by value.
//! Owner thread only. Loads run on the pool, but nothing from the request is touched on a worker thread.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets.zig");
const reference = @import("reference.zig");
const bindings = @import("bindings.zig");
const providers = @import("providers.zig");
const template = @import("template.zig");
const reference_request = @import("reference_request.zig");

const AssetHandle = assets.AssetHandle;
const AssetRequest = assets.AssetRequest;
const AssetRef = reference.AssetRef;
const LeaseToken = reference.LeaseToken;
const FixedUri = reference.FixedUri;
const EntityAssetBindings = bindings.EntityAssetBindings;
const AssetTemplate = template.AssetTemplate;
const BindingTable = template.BindingTable;

/// Lifecycle state of a `TemplateRequest`. `pending` moves to `ready`, `failed` or `cancelled`. `ready` moves to
/// `committed` or `cancelled`. The other states are final.
pub const TemplateRequestState = reference_request.ReferenceRequestState;

/// Readiness a `TemplateRequest` requires before it is ready. Same meaning as for `ReferenceRequest`: `loaded` needs
/// every slot committed in the cache, and `cpu_ready` also needs each slot's dependencies to be ready.
pub const TemplateReadiness = reference_request.ReferenceReadiness;

/// Asynchronous instancing of the template `T`, prepared on a `TaskPool`. See the module doc for the lifecycle.
pub fn TemplateRequest(comptime T: type) type {
    comptime {
        if (@typeInfo(T) != .@"struct") @compileError("TemplateRequest expects a component struct, found " ++ @typeName(T));
    }
    const slot_count = reference.leaseFieldCount(T);

    return struct {
        scope: *EntityAssetBindings,
        readiness: TemplateReadiness,
        /// Optional diagnostic that a failing slot fills. Borrowed from the caller of `prepare`.
        report: ?*bindings.BindingDiagnostic,
        /// Name of the template, used in diagnostics. Borrowed from the template.
        template_name: []const u8,
        /// Component defaults. `commit` replaces every asset field with the request's leases.
        value: T,
        state_value: TemplateRequestState = .pending,
        failure_value: ?anyerror = null,
        /// One entry per `AssetLease` field of `T`, in declaration order.
        slots: [slot_count]Slot = @splat(Slot{}),

        const Self = @This();

        /// State of one asset slot of the request.
        const Slot = struct {
            /// Component field of the slot, for diagnostics.
            field: []const u8 = "",
            /// Canonical URI of the slot. Empty for an optional slot that stays `AssetLease.none`.
            uri: FixedUri = .{},
            /// Provider that resolves the slot: the one it names, or the one its URI scheme names. `null` means
            /// default resolution.
            provider: ?providers.Provider = null,
            /// Load of the slot's base asset, started by `prepare` and completed by `poll`.
            load: ?AssetRequest = null,
            /// The slot waits for the load that an earlier slot with the same base asset holds.
            waits: bool = false,
            /// Lease the request holds for the slot. Serial 0 means none. It moves to the entity on commit.
            token: LeaseToken = .{},
            /// Handle of the leased asset, valid while `token` is set.
            handle: AssetHandle = .{ .index = 0, .generation = 0 },
        };

        /// Outcome of polling one slot: finished, or waiting for a load.
        const PollOutcome = enum { done, waiting };

        /// Resolves every slot of `tpl` for `table` and starts the loads it needs. Errors: `UndeclaredAssetField` and
        /// `MissingAssetBinding` from the template's rules, `UnknownProvider` for a slot whose provider the table does not
        /// register, `InvalidAssetUri`, `PathTraversalRejected`, `UriTooLong`, the errors of `AssetService.requestLoad`
        /// (`AssetSourceNotFound`, `ImporterNotFound`, `AssetImportAlreadyPending`, ...), and `error.OutOfMemory`. When `table.report` is set it is cleared first, and a failure fills it with the failing slot.
        /// On error every load started so far is cancelled, so nothing remains retained.
        pub fn prepare(
            scope: *EntityAssetBindings,
            pool: *engine.TaskPool,
            tpl: *const AssetTemplate(T),
            table: BindingTable,
            readiness: TemplateReadiness,
        ) !Self {
            return prepareWithPriorLoads(scope, pool, tpl, table, readiness, &.{});
        }

        /// Internal preparation seam used by `TemplateBatchRequest` to avoid duplicate base-asset loads.
        fn prepareWithPriorLoads(
            scope: *EntityAssetBindings,
            pool: *engine.TaskPool,
            tpl: *const AssetTemplate(T),
            table: BindingTable,
            readiness: TemplateReadiness,
            prior_loads: []const FixedUri,
        ) !Self {
            if (table.report) |out| out.* = .{};
            var self = Self{
                .scope = scope,
                .readiness = readiness,
                .report = table.report,
                .template_name = tpl.name,
                .value = tpl.value,
            };
            errdefer self.releaseHeld();

            const info = @typeInfo(T).@"struct";
            var index: usize = 0;
            inline for (info.field_names, info.field_types) |field_name, FieldType| {
                if (comptime reference.isAssetLease(FieldType)) {
                    try self.planSlot(pool, tpl, table, index, field_name, prior_loads);
                    index += 1;
                }
            }
            return self;
        }

        /// Current state without side effects. Call `poll` to advance a pending request.
        pub fn state(self: *const Self) TemplateRequestState {
            return self.state_value;
        }

        /// The error that failed the request, or `null` when it has not failed or was cancelled by the caller.
        pub fn failure(self: *const Self) ?anyerror {
            return self.failure_value;
        }

        /// Number of leases the request currently holds. Zero once committed, cancelled or failed.
        pub fn leaseCount(self: *const Self) usize {
            var count: usize = 0;
            for (&self.slots) |*slot| {
                if (slot.token.serial != 0) count += 1;
            }
            return count;
        }

        /// Advances the request from the owner thread without waiting. Finished loads are completed, and every slot
        /// whose asset is available takes its lease. Returns the state after the pass. A finished or cancelled
        /// request is returned unchanged. When the task pool cannot run work in the background, each call runs one
        /// queued task itself; see `engine.TaskPool.pump`.
        pub fn poll(self: *Self) TemplateRequestState {
            if (self.state_value != .pending) return self.state_value;

            for (&self.slots) |*slot| {
                if (slot.load) |*load| if (load.pump()) break;
            }

            const info = @typeInfo(T).@"struct";
            var waiting = false;
            var index: usize = 0;
            inline for (info.field_names, info.field_types) |field_name, FieldType| {
                if (comptime reference.isAssetLease(FieldType)) {
                    const slot = &self.slots[index];
                    index += 1;
                    const outcome = self.pollSlot(FieldType, slot) catch |err| {
                        self.noteFailure(field_name, slot);
                        return self.fail(err);
                    };
                    if (outcome == .waiting) waiting = true;
                }
            }
            if (waiting) return .pending;

            if (self.readiness == .cpu_ready) {
                for (&self.slots) |*slot| {
                    if (slot.token.serial != 0 and !self.scope.service.isLoadedWithDependencies(slot.handle)) {
                        return self.fail(error.DependencyNotReady);
                    }
                }
            }
            self.state_value = .ready;
            return .ready;
        }

        /// Creates a new entity holding the template value, with the request's leases adopted by the scope.
        /// Requires `ready`. Errors: `RequestNotReady`, `OutOfMemory`, and World errors from `spawn` or `set`. On error the
        /// request stays `ready` and still holds its leases, and no entity remains.
        pub fn commitSpawn(self: *Self) !engine.EntityHandle {
            if (self.state_value != .ready) return error.RequestNotReady;
            const scope = self.scope;
            const count = self.leaseCount();

            // Scope capacity and the token list are reserved first, so that nothing below can fail after the adoption.
            if (count > 0) try scope.reserve();
            const tokens: ?[]LeaseToken = if (count > 0) try scope.allocator.alloc(LeaseToken, count) else null;
            errdefer if (tokens) |owned| scope.allocator.free(owned);

            const entity = try scope.world.spawn();
            errdefer _ = scope.world.despawn(entity) catch false;
            try scope.world.set(entity, T, self.buildValue());

            if (tokens) |owned| {
                self.collectTokens(owned);
                scope.adopt(entity, owned);
            }
            self.transferred();
            return entity;
        }

        /// Replaces the component `T` of `entity` with the template value and the request's leases, under the managed write
        /// protocol: the leases the entity held before are released once the write commits. Requires `ready`.
        /// Errors: `RequestNotReady`, the write's errors (`InvalidEntity`, `LeaseRevoked`, `ReleasedAsset`, ...). When it fails,
        /// the entity keeps its old component and leases, the request stays `ready` with its leases held, and the failing slot
        /// is named in the report when one was given.
        pub fn commitTo(self: *Self, entity: engine.EntityHandle) !void {
            if (self.state_value != .ready) return error.RequestNotReady;
            var write = try self.scope.prepareSetReport(entity, T, self.buildValue(), self.report);
            defer write.abort();
            _ = try write.commit();
            self.transferred();
        }

        /// Cancels a `pending` request, or releases a `ready` one that was not committed. Every lease held is released and
        /// every load still in flight is cancelled and joined. Returns `false` when the state is final.
        pub fn cancel(self: *Self) bool {
            if (self.state_value != .pending and self.state_value != .ready) return false;
            self.releaseHeld();
            self.state_value = .cancelled;
            return true;
        }

        /// Releases whatever the request still holds, cancelling loads in flight. Safe in every state.
        pub fn deinit(self: *Self) void {
            self.releaseHeld();
            self.* = undefined;
        }

        /// Resolves the source of one slot and starts its load, if it needs one. See `prepare`.
        fn planSlot(
            self: *Self,
            pool: *engine.TaskPool,
            tpl: *const AssetTemplate(T),
            table: BindingTable,
            index: usize,
            field_name: []const u8,
            prior_loads: []const FixedUri,
        ) !void {
            const slot = &self.slots[index];
            slot.field = field_name;

            const target = (tpl.effectiveTarget(table, field_name) catch |err| {
                bindings.noteSlot(table.report, @typeName(T), tpl.name, field_name, "", "");
                return err;
            }) orelse return;
            const uri = FixedUri.normalized(target.uri) catch |err| {
                bindings.noteSlot(table.report, @typeName(T), tpl.name, field_name, target.uri, target.provider orelse "");
                return err;
            };
            slot.uri = uri;
            slot.provider = resolveProvider(table, target.provider, uri.text()) catch |err| {
                bindings.noteSlot(table.report, @typeName(T), tpl.name, field_name, uri.text(), target.provider orelse "");
                return err;
            };
            // A provider slot is resolved on the owner thread in `poll`, so nothing is loaded in the background for it.
            if (slot.provider != null) return;

            const base = reference_request.baseText(uri.text());
            if ((try self.scope.service.findByUri(base)) != null) return;
            if (self.earlierLoads(index, base) or hasPriorLoad(prior_loads, base)) {
                slot.waits = true;
                return;
            }
            slot.load = self.scope.service.requestLoad(pool, base) catch |err| {
                // The base asset became live after the check above: its labels resolve in `poll` without a load.
                if (err == error.AssetAlreadyLoaded) return;
                bindings.noteSlot(table.report, @typeName(T), tpl.name, field_name, uri.text(), "");
                return err;
            };
        }

        /// Whether a slot before `index` holds a load of the base asset `base`.
        fn earlierLoads(self: *const Self, index: usize, base: []const u8) bool {
            for (self.slots[0..index]) |*earlier| {
                if (earlier.load != null and std.mem.eql(u8, reference_request.baseText(earlier.uri.text()), base)) return true;
            }
            return false;
        }

        /// Acquires the lease of one slot when its asset is available. A provider slot is resolved by its provider.
        fn pollSlot(self: *Self, comptime FieldType: type, slot: *Slot) !PollOutcome {
            if (slot.uri.len == 0 or slot.token.serial != 0) return .done;
            const service = self.scope.service;

            if (slot.load) |*load| {
                if (load.state() == .loading) return .waiting;
                const outcome = load.complete();
                load.deinit();
                slot.load = null;
                _ = try outcome;
            } else if (slot.waits) {
                // A duplicate waits until the earlier slot's load has committed the base asset.
                if ((try service.findByUri(reference_request.baseText(slot.uri.text()))) == null) return .waiting;
            }

            const lease: FieldType = if (slot.provider) |provider|
                try self.scope.leases.acquire(service, self.scope.owner, providers.ProviderRef(FieldType.Asset).init(provider, slot.uri.text()))
            else
                try self.scope.leases.acquire(service, self.scope.owner, AssetRef(FieldType.Asset).init(slot.uri.text()));
            slot.token = lease.token;
            slot.handle = lease.handle.raw;
            return .done;
        }

        /// Records the failing slot of `poll` in the report, when one was given.
        fn noteFailure(self: *const Self, field_name: []const u8, slot: *const Slot) void {
            bindings.noteSlot(self.report, @typeName(T), self.template_name, field_name, slot.uri.text(), if (slot.provider) |p| p.name else "");
        }

        /// Records `err`, releases everything the request holds and returns the new state. A cancelled load gives `cancelled`.
        fn fail(self: *Self, err: anyerror) TemplateRequestState {
            self.failure_value = err;
            self.releaseHeld();
            self.state_value = if (err == error.Canceled) .cancelled else .failed;
            return self.state_value;
        }

        /// Cancels and joins the loads still held, and releases the leases still held.
        fn releaseHeld(self: *Self) void {
            for (&self.slots) |*slot| {
                if (slot.load) |*load| {
                    load.deinit();
                    slot.load = null;
                }
                if (slot.token.serial != 0) {
                    // A stale token only fails to release what is already gone, so the error is not a leak.
                    self.scope.leases.releaseToken(self.scope.service, slot.token) catch {};
                    slot.token = .{};
                }
            }
        }

        /// The component value with each asset field set to the request's lease, or to `none` for an unbound slot.
        fn buildValue(self: *const Self) T {
            var value = self.value;
            const info = @typeInfo(T).@"struct";
            var index: usize = 0;
            inline for (info.field_names, info.field_types) |field_name, FieldType| {
                if (comptime reference.isAssetLease(FieldType)) {
                    const slot = &self.slots[index];
                    @field(value, field_name) = if (slot.token.serial != 0)
                        FieldType{ .token = slot.token, .handle = .{ .raw = slot.handle }, .uri = slot.uri }
                    else
                        FieldType.none;
                    index += 1;
                }
            }
            return value;
        }

        /// Writes the tokens of the held leases into `out`, which must have room for `leaseCount()` tokens.
        fn collectTokens(self: *const Self, out: []LeaseToken) void {
            var index: usize = 0;
            for (&self.slots) |*slot| {
                if (slot.token.serial != 0) {
                    out[index] = slot.token;
                    index += 1;
                }
            }
            std.debug.assert(index == out.len);
        }

        /// Moves the request to `committed` after its leases moved to an entity. The request holds nothing afterwards.
        fn transferred(self: *Self) void {
            for (&self.slots) |*slot| slot.token = .{};
            self.state_value = .committed;
        }
    };
}

/// The provider for a slot: the one it names, which must be registered in `registry`, or else the one that the URI's
/// scheme names. `null` means default resolution. Errors: `UnknownProvider` for a name the registry does not hold.
/// Asynchronously prepares several templates of the same component type. Duplicate default-provider base URIs
/// share one in-flight load; each template still acquires its own lease. `commitSpawnAll` creates every entity or
/// rolls all of them back before moving any lease into the entity scope.
pub fn TemplateBatchRequest(comptime T: type) type {
    const Request = TemplateRequest(T);
    return struct {
        allocator: std.mem.Allocator,
        scope: *EntityAssetBindings,
        requests: []Request,
        state_value: TemplateRequestState = .pending,
        failure_value: ?anyerror = null,

        const Self = @This();

        /// Starts loads for `templates` and returns without waiting. Requests are prepared in slice order, so
        /// repeated base URIs are owned by their first slot and later slots wait for that load to publish.
        /// On error, every earlier request is deinitialized and its in-flight loads are cancelled.
        pub fn prepare(
            allocator: std.mem.Allocator,
            scope: *EntityAssetBindings,
            pool: *engine.TaskPool,
            templates: []const *const AssetTemplate(T),
            table: BindingTable,
            readiness: TemplateReadiness,
        ) !Self {
            const requests = try allocator.alloc(Request, templates.len);
            var initialized: usize = 0;
            errdefer {
                for (requests[0..initialized]) |*request| request.deinit();
                allocator.free(requests);
            }

            var prior_loads: std.ArrayList(FixedUri) = .empty;
            defer prior_loads.deinit(allocator);
            for (templates, 0..) |template_value, index| {
                requests[index] = try Request.prepareWithPriorLoads(scope, pool, template_value, table, readiness, prior_loads.items);
                initialized += 1;
                for (requests[index].slots) |slot| {
                    if (slot.load != null) try prior_loads.append(allocator, slot.uri);
                }
            }
            return .{ .allocator = allocator, .scope = scope, .requests = requests };
        }

        /// Current batch state. Call `poll` to complete loads.
        pub fn state(self: *const Self) TemplateRequestState {
            return self.state_value;
        }

        /// Failure from the first request that failed, or null before failure.
        pub fn failure(self: *const Self) ?anyerror {
            return self.failure_value;
        }

        /// Polls every request on the owner thread without waiting. A failed request cancels all other pending or
        /// ready requests and fails the batch. The batch becomes ready only when every request is ready.
        pub fn poll(self: *Self) TemplateRequestState {
            if (self.state_value != .pending) return self.state_value;
            var pending = false;
            for (self.requests) |*request| {
                const request_state = request.poll();
                if (request_state == .failed or request_state == .cancelled) {
                    self.failure_value = request.failure();
                    for (self.requests) |*other| {
                        if (other != request and (other.state() == .pending or other.state() == .ready)) _ = other.cancel();
                    }
                    self.state_value = if (request_state == .cancelled) .cancelled else .failed;
                    return self.state_value;
                }
                if (request_state == .pending) pending = true;
            }
            self.state_value = if (pending) .pending else .ready;
            return self.state_value;
        }

        /// Atomically spawns one entity per template. Any spawn or component-write failure despawns every entity
        /// created in this call and leaves all requests ready with their leases held. On success, lease tokens move
        /// into the scope and the returned entity slice is owned by the batch allocator.
        /// Errors: `RequestNotReady`, `OutOfMemory`, and World errors from `spawn` or `set`.
        pub fn commitSpawnAll(self: *Self) ![]engine.EntityHandle {
            if (self.state_value != .ready) return error.RequestNotReady;
            const entities = try self.allocator.alloc(engine.EntityHandle, self.requests.len);
            errdefer self.allocator.free(entities);

            var adopted_count: u32 = 0;
            for (self.requests) |request| {
                if (request.leaseCount() > 0) {
                    if (adopted_count == std.math.maxInt(u32)) return error.TooManyBindings;
                    adopted_count += 1;
                }
            }
            try self.scope.reserveAdditional(adopted_count);

            const token_lists = try self.allocator.alloc(?[]LeaseToken, self.requests.len);
            defer self.allocator.free(token_lists);
            @memset(token_lists, null);
            errdefer {
                for (token_lists) |tokens| if (tokens) |owned| self.scope.allocator.free(owned);
            }
            for (self.requests, token_lists) |request, *tokens| {
                const count = request.leaseCount();
                if (count > 0) tokens.* = try self.scope.allocator.alloc(LeaseToken, count);
            }

            var spawned: usize = 0;
            errdefer {
                for (entities[0..spawned]) |entity| _ = self.scope.world.despawn(entity) catch false;
            }
            for (self.requests, entities) |request, *entity| {
                entity.* = try self.scope.world.spawn();
                spawned += 1;
                try self.scope.world.set(entity.*, T, request.buildValue());
            }

            for (self.requests, entities, token_lists) |*request, entity, maybe_tokens| {
                if (maybe_tokens) |tokens| {
                    request.collectTokens(tokens);
                    self.scope.adopt(entity, tokens);
                }
                request.transferred();
            }
            self.state_value = .committed;
            return entities;
        }

        /// Cancels all pending or ready requests and releases their loads and leases.
        pub fn cancel(self: *Self) bool {
            if (self.state_value != .pending and self.state_value != .ready) return false;
            for (self.requests) |*request| _ = request.cancel();
            self.state_value = .cancelled;
            return true;
        }

        /// Releases every child request and the batch storage.
        pub fn deinit(self: *Self) void {
            for (self.requests) |*request| request.deinit();
            self.allocator.free(self.requests);
            self.* = undefined;
        }
    };
}

fn hasPriorLoad(prior_loads: []const FixedUri, base: []const u8) bool {
    for (prior_loads) |uri| if (std.mem.eql(u8, reference_request.baseText(uri.text()), base)) return true;
    return false;
}

fn resolveProvider(table: BindingTable, name: ?[]const u8, uri: []const u8) error{UnknownProvider}!?providers.Provider {
    if (name) |provider_name| {
        const registry = table.registry orelse return error.UnknownProvider;
        return registry.find(provider_name) orelse error.UnknownProvider;
    }
    return providers.routeFor(table.registry, uri);
}
