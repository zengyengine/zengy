//! Region definitions and budgeted prefab streaming for world-scale scenes.
//!
//! Preparation tickets own all inputs needed by a worker. Prepared plans are staged behind a
//! `World.VisibilityGate`, then exposed as one active region after entity creation, hierarchy
//! fixup, persistence-reference resolution, and lifecycle participants succeed.

const std = @import("std");
const engine = @import("engine");
const prefab_mod = @import("prefab.zig");

/// Stable authored identity for one region.
pub const RegionId = u128;

/// Axis-aligned region bounds in game-defined world units.
pub const RegionBounds = struct {
    min: [3]f32,
    max: [3]f32,

    /// Returns whether `point` lies inside the bounds, including their faces.
    pub fn contains(self: RegionBounds, point: [3]f32) bool {
        for (0..3) |axis| {
            if (!std.math.isFinite(point[axis]) or point[axis] < self.min[axis] or point[axis] > self.max[axis]) return false;
        }
        return true;
    }
};

/// Stable spawn location authored within a region.
pub const SpawnAnchor = struct {
    id: RegionId,
    position: [3]f32,
    rotation_xyzw: [4]f32 = .{ 0, 0, 0, 1 },
};

/// Directed portal connecting an anchor in this region to one in another region.
pub const RegionPortal = struct {
    id: RegionId,
    target_region: RegionId,
    source_anchor: RegionId,
    target_anchor: RegionId,
};

/// Region simulation detail. Non-full tiers call game code with elapsed game time rather than
/// running the engine's normal full-rate simulation for dormant actors.
pub const SimulationTier = enum {
    full,
    reduced,
    abstract,
};

/// Game-time policy for regions that are active but not simulated at full rate.
pub const SimulationPolicy = struct {
    tier: SimulationTier = .full,
    reduced_interval_ms: u64 = 1_000,
};

/// Immutable authored definition for a farm, village, interior, or other streamed region.
pub const RegionDefinition = struct {
    id: RegionId,
    scene_uri: []const u8,
    bounds: ?RegionBounds = null,
    portals: []const RegionPortal = &.{},
    spawn_anchors: []const SpawnAnchor = &.{},
    dependencies: []const RegionId = &.{},
    asset_uris: []const []const u8 = &.{},
    nav_asset_uris: []const []const u8 = &.{},
    load_priority: i32 = 0,
    simulation: SimulationPolicy = .{},
};

/// State for one region definition and its preparation generation.
pub const RegionState = enum {
    unloaded,
    preparing,
    ready,
    activating,
    active,
    deactivating,
    unloading,
    failed,
    cancelled,
};

/// Stage at which a region's last recoverable lifecycle error occurred.
pub const RegionFailureStage = enum { acquire, prepare, dependencies, activation, deactivation, capture, unload };

fn stageForState(state: RegionState) RegionFailureStage {
    return switch (state) {
        .preparing => .prepare,
        .ready => .dependencies,
        .activating, .active => .activation,
        .deactivating => .deactivation,
        .unloading => .unload,
        .unloaded, .failed, .cancelled => .prepare,
    };
}

/// Failure stage and stable error name for the last recoverable lifecycle error.
pub const RegionFailure = struct {
    stage: RegionFailureStage,
    error_name: []const u8,
};

/// Options that cap retained prepared plans, staged entities, and region-owned entities.
pub const CellStreamerOptions = struct {
    /// Maximum resident plus reserved region-owned entity count.
    max_owned_entities: usize = 1_000_000,
    /// Maximum aggregate prepared-plan, staged entity, and reserved stage-slot count.
    max_staged_entities: usize = 100_000,
};

/// Per-frame entity, operation, and monotonic-time budget.
pub const UpdateBudget = struct {
    /// Maximum number of entities spawned and despawned in one update.
    max_entities: usize = 1_024,
    /// Maximum state and entity operations in one update.
    max_operations: usize = 2_048,
    /// Maximum elapsed awake-clock nanoseconds; zero disables this limit.
    max_work_ns: u64 = 2_000_000,
};

/// Work completed by one `CellStreamer.update` call.
pub const UpdateReport = struct {
    spawned_entities: usize = 0,
    despawned_entities: usize = 0,
    operations: usize = 0,
    state_transitions: usize = 0,
    elapsed_ns: u64 = 0,
};

/// Progress view for a region's current load or unload operation.
pub const RegionProgress = struct {
    state: RegionState,
    completed_entities: usize,
    total_entities: usize,
    failure: ?RegionFailure,
};

/// Current owned, staged, and reserved entity counts managed by the streamer.
pub const ResourceCounts = struct {
    owned_entities: usize,
    staged_entities: usize,
    reserved_owned_entities: usize,
    /// Prepared-plan and remaining stage-slot reservations combined.
    reserved_staged_entities: usize,
};

/// Generation-bearing token preventing stale worker results from publishing into a newer request.
pub const PreparationToken = struct {
    region_id: RegionId,
    generation: u64,
};

/// Owned, thread-safe preparation input. Its definition and state payload outlive the worker's use.
pub const PreparationTicket = struct {
    allocator: std.mem.Allocator,
    definition_arena: std.heap.ArenaAllocator,
    token: PreparationToken,
    definition: RegionDefinition,
    state_schema_version: u32,
    state_payload: []u8,
    /// Last successfully processed abstract-simulation game time copied into this worker ticket.
    simulation_time_ms: u64,

    /// Releases the copied region definition and prior saved state.
    pub fn deinit(self: *PreparationTicket) void {
        self.allocator.free(self.state_payload);
        self.definition_arena.deinit();
        self.* = undefined;
    }
};

/// Owned region state returned for storage in a game's `persistence.RegionStore`.
pub const RegionStateSnapshot = struct {
    id: RegionId,
    schema_version: u32,
    payload: []u8,
    /// Last successfully processed abstract-simulation game time.
    simulation_time_ms: u64,
};

/// Region hooks that connect generic streaming to asset, nav, physics, animation, audio, UI, and
/// game persistence services. Callbacks execute on the main thread except worker preparation.
pub const LifecycleHooks = struct {
    context: ?*anyopaque = null,
    /// Retains this region's asset and navigation dependencies before preparation starts.
    acquire_fn: ?*const fn (?*anyopaque, *const RegionDefinition) anyerror!void = null,
    /// Releases the retained dependencies after cancellation, failure cleanup, or unload.
    release_fn: ?*const fn (?*anyopaque, *const RegionDefinition) void = null,
    /// Returns true when all asset and navigation URIs in the definition are ready to activate.
    dependencies_ready_fn: ?*const fn (?*anyopaque, *const RegionDefinition) anyerror!bool = null,
    /// Creates external region participants while entity queries are still visibility-gated.
    activate_fn: ?*const fn (?*anyopaque, *engine.World, *const RegionDefinition, []const engine.EntityHandle) anyerror!void = null,
    /// Deactivates participants; must be safe to retry after a partial failure.
    deactivate_fn: ?*const fn (?*anyopaque, *engine.World, *const RegionDefinition, []const engine.EntityHandle) anyerror!void = null,
    /// Captures and commits game-owned state before any region entity is despawned. Return null
    /// to preserve the previous payload; return an allocator-owned slice to replace it.
    capture_state_fn: ?*const fn (?*anyopaque, std.mem.Allocator, *engine.World, *const RegionDefinition, []const engine.EntityHandle) anyerror!?[]u8 = null,
    /// Advances reduced or abstract simulation using elapsed in-game milliseconds.
    simulation_tick_fn: ?*const fn (?*anyopaque, RegionId, SimulationTier, u64) anyerror!void = null,
    /// Observes state transitions, suitable for a loading overlay or diagnostics.
    state_changed_fn: ?*const fn (?*anyopaque, RegionId, RegionState, RegionState) void = null,
    /// Cancels a worker associated with a preparation ticket. The owner must later call
    /// `completePreparation` or publish its (possibly stale) result before shutdown can drain.
    cancel_preparation_fn: ?*const fn (?*anyopaque, PreparationToken) void = null,
};

/// Regional streamer that extends prefab preparation with dependency readiness, staged activation,
/// visibility gates, budgeted teardown, persistence state, and explicit shutdown draining.
pub const CellStreamer = struct {
    allocator: std.mem.Allocator,
    options: CellStreamerOptions,
    hooks: LifecycleHooks = .{},
    regions: std.AutoHashMapUnmanaged(RegionId, *RegionRuntime) = .empty,
    ordered_scratch: std.ArrayList(*RegionRuntime) = .empty,
    next_sequence: u64 = 1,
    update_generation: u64 = 0,
    game_clock_ms: u64 = 0,
    owned_entity_count: usize = 0,
    staged_entity_count: usize = 0,
    reserved_staged_entities: usize = 0,
    reserved_owned_entities: usize = 0,
    observer_world: ?*engine.World = null,
    despawn_observer_id: ?engine.World.DespawnObserverId = null,
    updating: bool = false,
    shutting_down: bool = false,

    const OwnedDefinition = struct {
        arena: std.heap.ArenaAllocator,
        value: RegionDefinition,

        fn clone(allocator: std.mem.Allocator, source: RegionDefinition) !OwnedDefinition {
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const a = arena.allocator();
            var value = source;
            value.scene_uri = try a.dupe(u8, source.scene_uri);
            value.portals = try a.dupe(RegionPortal, source.portals);
            value.spawn_anchors = try a.dupe(SpawnAnchor, source.spawn_anchors);
            value.dependencies = try a.dupe(RegionId, source.dependencies);
            const assets = try a.alloc([]const u8, source.asset_uris.len);
            for (source.asset_uris, 0..) |uri, index| assets[index] = try a.dupe(u8, uri);
            value.asset_uris = assets;
            const nav_assets = try a.alloc([]const u8, source.nav_asset_uris.len);
            for (source.nav_asset_uris, 0..) |uri, index| nav_assets[index] = try a.dupe(u8, uri);
            value.nav_asset_uris = nav_assets;
            return .{ .arena = arena, .value = value };
        }

        fn deinit(self: *OwnedDefinition) void {
            self.arena.deinit();
        }
    };

    const RegionRuntime = struct {
        allocator: std.mem.Allocator,
        definition: OwnedDefinition,
        state: RegionState = .unloaded,
        generation: u64 = 0,
        sequence: u64 = 0,
        gate: engine.VisibilityGate = .{},
        plan: ?prefab_mod.Prepared = null,
        opts: prefab_mod.InstantiateOptions = .{},
        handles: []engine.EntityHandle = &.{},
        spawned_count: usize = 0,
        link_cursor: usize = 0,
        unload_cursor: usize = 0,
        rollback_cursor: usize = 0,
        last_error_update: u64 = 0,
        staged_reservation: usize = 0,
        owned_reservation: usize = 0,
        activation_hook_finished: bool = false,
        participant_entered: bool = false,
        participants_deactivated: bool = false,
        state_captured: bool = false,
        assets_retained: bool = false,
        preparation_in_flight: ?u64 = null,
        state_schema_version: u32 = 1,
        state_payload: ?[]u8 = null,
        simulation_time_ms: u64 = 0,
        simulation: SimulationPolicy,
        failure: ?RegionFailure = null,

        fn deinit(self: *RegionRuntime) void {
            if (self.plan) |*plan| plan.deinit();
            if (self.handles.len > 0) self.allocator.free(self.handles);
            if (self.state_payload) |payload| self.allocator.free(payload);
            self.definition.deinit();
            self.allocator.destroy(self);
        }
    };

    /// Creates an empty streamer with finite default staging and ownership budgets.
    pub fn init(allocator: std.mem.Allocator) CellStreamer {
        return initWithOptions(allocator, .{});
    }

    /// Creates a streamer with explicit region-owned entity limits.
    pub fn initWithOptions(allocator: std.mem.Allocator, options: CellStreamerOptions) CellStreamer {
        return .{ .allocator = allocator, .options = options };
    }

    /// Releases definitions and saved-state buffers. Every region must be settled and resource-free.
    /// If `update` has registered a World observer, that World must outlive this streamer so the observer can be removed.
    pub fn deinit(self: *CellStreamer) void {
        if (self.observer_world) |world| {
            if (self.despawn_observer_id) |id| _ = world.removeDespawnObserver(id);
        }
        std.debug.assert(self.owned_entity_count == 0 and self.staged_entity_count == 0);
        std.debug.assert(self.reserved_staged_entities == 0 and self.reserved_owned_entities == 0);
        var it = self.regions.valueIterator();
        while (it.next()) |runtime_ptr| {
            const runtime = runtime_ptr.*;
            std.debug.assert(runtime.handles.len == 0);
            std.debug.assert(runtime.plan == null);
            std.debug.assert(runtime.preparation_in_flight == null);
            std.debug.assert(!runtime.assets_retained);
            std.debug.assert(runtime.staged_reservation == 0 and runtime.owned_reservation == 0);
            std.debug.assert(!runtime.gate.isActive());
            std.debug.assert(!runtime.participant_entered);
            std.debug.assert(runtime.state == .unloaded or runtime.state == .failed or runtime.state == .cancelled);
            runtime.deinit();
        }
        self.regions.deinit(self.allocator);
        self.ordered_scratch.deinit(self.allocator);
        self.* = undefined;
    }

    /// Replaces integration callbacks before region definitions are registered.
    pub fn setLifecycleHooks(self: *CellStreamer, hooks: LifecycleHooks) !void {
        if (self.regions.count() != 0) return error.RegionsAlreadyDefined;
        self.hooks = hooks;
    }

    /// Registers one immutable region definition under its stable ID.
    pub fn defineRegion(self: *CellStreamer, region_definition: RegionDefinition) !void {
        if (self.shutting_down) return error.StreamerShuttingDown;
        try validateDefinition(region_definition);
        if (region_definition.simulation.tier != .full and self.hooks.simulation_tick_fn == null) return error.SimulationHandlerMissing;
        if (self.regions.contains(region_definition.id)) return error.DuplicateRegionId;
        const runtime = try self.allocator.create(RegionRuntime);
        const owned = OwnedDefinition.clone(self.allocator, region_definition) catch |err| {
            self.allocator.destroy(runtime);
            return err;
        };
        runtime.* = .{ .allocator = self.allocator, .definition = owned, .simulation = region_definition.simulation };
        self.regions.put(self.allocator, region_definition.id, runtime) catch |err| {
            runtime.deinit();
            return err;
        };
    }

    /// Returns a borrowed immutable definition or null for an unknown region.
    pub fn definition(self: *const CellStreamer, id: RegionId) ?*const RegionDefinition {
        const runtime = self.regions.get(id) orelse return null;
        return &runtime.definition.value;
    }

    /// Returns the lifecycle state for `id`, or null if it is not defined.
    pub fn state(self: *const CellStreamer, id: RegionId) ?RegionState {
        const runtime = self.regions.get(id) orelse return null;
        return runtime.state;
    }

    /// Returns current progress and the last recoverable error for a defined region.
    pub fn progress(self: *const CellStreamer, id: RegionId) ?RegionProgress {
        const runtime = self.regions.get(id) orelse return null;
        const total = if (runtime.plan) |plan| plan.entities.len else runtime.handles.len;
        const completed = switch (runtime.state) {
            .activating => runtime.spawned_count,
            .unloading => runtime.handles.len -| runtime.unload_cursor,
            .failed, .cancelled => runtime.spawned_count -| runtime.rollback_cursor,
            .active => runtime.handles.len,
            else => 0,
        };
        return .{ .state = runtime.state, .completed_entities = completed, .total_entities = total, .failure = runtime.failure };
    }

    /// Returns bounded entity counters for diagnostics and load-budget tuning.
    pub fn resourceCounts(self: *const CellStreamer) ResourceCounts {
        return .{
            .owned_entities = self.owned_entity_count,
            .staged_entities = self.staged_entity_count,
            .reserved_owned_entities = self.reserved_owned_entities,
            .reserved_staged_entities = self.reserved_staged_entities,
        };
    }

    /// Begins preparation and returns a new request generation. Dependencies must be defined;
    /// they may prepare independently and must be active before this region can activate.
    pub fn requestRegion(self: *CellStreamer, id: RegionId) !PreparationToken {
        if (self.shutting_down) return error.StreamerShuttingDown;
        const runtime = self.regions.get(id) orelse return error.UnknownRegion;
        try self.validateDependencyTree(id);
        if (runtime.preparation_in_flight != null or runtime.handles.len != 0 or runtime.plan != null or runtime.assets_retained) return error.RegionCleanupPending;
        if (runtime.state != .unloaded and runtime.state != .failed and runtime.state != .cancelled) return error.RegionAlreadyRequested;
        if (runtime.generation == std.math.maxInt(u64)) return error.RequestGenerationExhausted;
        if (self.next_sequence == std.math.maxInt(u64)) return error.RequestSequenceExhausted;

        if (self.hooks.acquire_fn) |acquire| {
            acquire(self.hooks.context, &runtime.definition.value) catch |err| {
                runtime.failure = .{ .stage = .acquire, .error_name = @errorName(err) };
                self.setState(runtime, .failed);
                return err;
            };
            runtime.assets_retained = true;
        }
        runtime.generation += 1;
        runtime.sequence = self.next_sequence;
        self.next_sequence += 1;
        runtime.failure = null;
        runtime.state_captured = false;
        self.setState(runtime, .preparing);
        return .{ .region_id = id, .generation = runtime.generation };
    }

    /// Copies worker inputs for a live preparation request. The returned ticket is caller-owned.
    pub fn preparationTicket(self: *CellStreamer, token: PreparationToken) !PreparationTicket {
        const runtime = self.regions.get(token.region_id) orelse return error.UnknownRegion;
        if (runtime.state != .preparing or runtime.generation != token.generation) return error.StalePreparation;
        if (runtime.preparation_in_flight != null) return error.PreparationAlreadyRunning;
        var owned = try OwnedDefinition.clone(self.allocator, runtime.definition.value);
        errdefer owned.deinit();
        const payload = try self.allocator.dupe(u8, runtime.state_payload orelse &.{});
        errdefer self.allocator.free(payload);
        runtime.preparation_in_flight = token.generation;
        return .{
            .allocator = self.allocator,
            .definition_arena = owned.arena,
            .token = token,
            .definition = owned.value,
            .state_schema_version = runtime.state_schema_version,
            .state_payload = payload,
            .simulation_time_ms = runtime.simulation_time_ms,
        };
    }

    /// Publishes a prepared plan. Ownership is consumed in all cases; false means a cancelled or
    /// superseded generation completed late and its plan was discarded.
    pub fn publishPrepared(
        self: *CellStreamer,
        token: PreparationToken,
        plan: prefab_mod.Prepared,
        opts: prefab_mod.InstantiateOptions,
    ) !bool {
        var owned_plan = plan;
        var plan_owned = true;
        defer if (plan_owned) owned_plan.deinit();
        const runtime = self.regions.get(token.region_id) orelse return false;
        if (runtime.preparation_in_flight != token.generation) return false;
        runtime.preparation_in_flight = null;
        if (runtime.state != .preparing or runtime.generation != token.generation) {
            self.releaseAssets(runtime);
            return false;
        }
        if (owned_plan.top_level > owned_plan.entities.len) {
            runtime.failure = .{ .stage = .prepare, .error_name = @errorName(error.InvalidPreparedPlan) };
            self.releaseAssets(runtime);
            self.setState(runtime, .failed);
            return error.InvalidPreparedPlan;
        }
        if (owned_plan.entities.len > self.options.max_owned_entities) {
            runtime.failure = .{ .stage = .prepare, .error_name = @errorName(error.RegionExceedsCapacity) };
            self.releaseAssets(runtime);
            self.setState(runtime, .failed);
            return error.RegionExceedsCapacity;
        }
        const staged_and_reserved = std.math.add(usize, self.staged_entity_count, self.reserved_staged_entities) catch {
            runtime.failure = .{ .stage = .prepare, .error_name = @errorName(error.EntityCapacityExceeded) };
            self.releaseAssets(runtime);
            self.setState(runtime, .failed);
            return error.EntityCapacityExceeded;
        };
        const plan_and_stage_slots = std.math.mul(usize, owned_plan.entities.len, 2) catch {
            runtime.failure = .{ .stage = .prepare, .error_name = @errorName(error.EntityCapacityExceeded) };
            self.releaseAssets(runtime);
            self.setState(runtime, .failed);
            return error.EntityCapacityExceeded;
        };
        const staged_total = std.math.add(usize, staged_and_reserved, plan_and_stage_slots) catch {
            runtime.failure = .{ .stage = .prepare, .error_name = @errorName(error.EntityCapacityExceeded) };
            self.releaseAssets(runtime);
            self.setState(runtime, .failed);
            return error.EntityCapacityExceeded;
        };
        if (staged_total > self.options.max_staged_entities) {
            runtime.failure = .{ .stage = .prepare, .error_name = @errorName(error.RegionExceedsCapacity) };
            self.releaseAssets(runtime);
            self.setState(runtime, .failed);
            return error.RegionExceedsCapacity;
        }
        self.validatePreparedPlan(owned_plan.entities) catch |err| {
            runtime.failure = .{ .stage = .prepare, .error_name = @errorName(err) };
            self.releaseAssets(runtime);
            self.setState(runtime, .failed);
            return err;
        };
        runtime.plan = owned_plan;
        plan_owned = false;
        runtime.staged_reservation = plan_and_stage_slots;
        self.reserved_staged_entities += runtime.staged_reservation;
        runtime.opts = opts;
        runtime.link_cursor = if (opts.link == null and !prefab_mod.hasLinks(owned_plan.entities, opts)) owned_plan.entities.len else 0;
        self.setState(runtime, .ready);
        return true;
    }

    fn validatePreparedPlan(self: *const CellStreamer, entities: []const prefab_mod.PreparedEntity) !void {
        const colors = try self.allocator.alloc(u8, entities.len);
        defer self.allocator.free(colors);
        @memset(colors, 0);
        for (entities, 0..) |entity, index| {
            if (entity.parent) |parent| {
                const parent_index: usize = @intCast(parent);
                if (parent_index >= entities.len or parent_index == index) return error.InvalidPreparedPlan;
            }
        }
        for (entities, 0..) |_, start| {
            if (colors[start] != 0) continue;
            var current: ?usize = start;
            while (current) |index| {
                if (colors[index] == 1) return error.PreparedParentCycle;
                if (colors[index] == 2) break;
                colors[index] = 1;
                current = if (entities[index].parent) |parent| @as(usize, @intCast(parent)) else null;
            }
            current = start;
            while (current) |index| {
                if (colors[index] == 2) break;
                colors[index] = 2;
                current = if (entities[index].parent) |parent| @as(usize, @intCast(parent)) else null;
            }
        }
    }

    /// Marks worker preparation complete after it failed without a plan and releases retained assets.
    pub fn failPreparation(self: *CellStreamer, token: PreparationToken, err: anyerror) bool {
        const runtime = self.regions.get(token.region_id) orelse return false;
        if (runtime.preparation_in_flight != token.generation) return false;
        runtime.preparation_in_flight = null;
        if (runtime.generation != token.generation or runtime.state != .preparing) {
            self.releaseAssets(runtime);
            return false;
        }
        runtime.failure = .{ .stage = .prepare, .error_name = @errorName(err) };
        self.releaseAssets(runtime);
        self.setState(runtime, .failed);
        return true;
    }

    /// Acknowledges that a cancelled worker no longer uses its copied ticket or retained assets.
    pub fn completePreparation(self: *CellStreamer, token: PreparationToken) bool {
        const runtime = self.regions.get(token.region_id) orelse return false;
        if (runtime.preparation_in_flight != token.generation) return false;
        if (runtime.state == .preparing and runtime.generation == token.generation and !self.shutting_down) return false;
        runtime.preparation_in_flight = null;
        if (runtime.generation != token.generation or runtime.state == .cancelled or self.shutting_down) self.releaseAssets(runtime);
        return true;
    }

    /// Cancels a preparation or begins deactivation for an active region.
    pub fn cancelRegion(self: *CellStreamer, id: RegionId) !bool {
        const runtime = self.regions.get(id) orelse return false;
        switch (runtime.state) {
            .preparing => {
                if (runtime.generation == std.math.maxInt(u64)) return error.RequestGenerationExhausted;
                runtime.generation += 1;
                if (runtime.preparation_in_flight) |generation| {
                    if (self.hooks.cancel_preparation_fn) |cancel| cancel(self.hooks.context, .{ .region_id = id, .generation = generation });
                } else self.releaseAssets(runtime);
                self.setState(runtime, .cancelled);
                return true;
            },
            .ready => {
                if (runtime.plan) |*plan| plan.deinit();
                runtime.plan = null;
                self.reserved_staged_entities -= runtime.staged_reservation;
                runtime.staged_reservation = 0;
                self.releaseAssets(runtime);
                self.setState(runtime, .cancelled);
                return true;
            },
            .activating => {
                self.failActivation(runtime, error.Cancelled, .cancelled);
                return true;
            },
            .active => {
                if (self.hasResidentDependents(id)) return error.RegionHasActiveDependents;
                self.setState(runtime, .deactivating);
                runtime.participants_deactivated = false;
                runtime.state_captured = false;
                return true;
            },
            .unloaded, .failed, .cancelled => return false,
            .deactivating, .unloading => return false,
        }
    }

    /// Starts orderly teardown of an active region. The gate closes during the next update.
    pub fn beginUnload(self: *CellStreamer, id: RegionId) bool {
        const runtime = self.regions.get(id) orelse return false;
        if (runtime.state != .active or self.hasResidentDependents(id)) return false;
        runtime.participants_deactivated = false;
        runtime.state_captured = false;
        self.setState(runtime, .deactivating);
        return true;
    }

    /// Advances activation, deactivation, and unloading under entity, operation, and time budgets.
    /// `io` supplies the monotonic clock. Lifecycle callbacks must themselves be bounded. A local region
    /// failure is recorded and independent regions still progress; after that pass `update` returns the first
    /// local error. Allocation failures abort immediately because rollback bookkeeping may be incomplete.
    pub fn update(self: *CellStreamer, world: *engine.World, io: std.Io, budget: UpdateBudget) !UpdateReport {
        if (self.updating) return error.ReentrantUpdate;
        self.updating = true;
        defer self.updating = false;
        try world.checkMutable();
        try self.ensureDespawnObserver(world);
        const started = std.Io.Clock.now(.awake, io);
        self.update_generation +%= 1;
        if (self.update_generation == 0) self.update_generation = 1;
        var report: UpdateReport = .{};
        var first_region_error: ?anyerror = null;
        self.ordered_scratch.clearRetainingCapacity();
        try self.ordered_scratch.ensureTotalCapacity(self.allocator, @intCast(self.regions.count()));
        var it = self.regions.valueIterator();
        while (it.next()) |runtime| self.ordered_scratch.appendAssumeCapacity(runtime.*);
        std.mem.sort(*RegionRuntime, self.ordered_scratch.items, {}, lessRuntime);

        while (report.operations < budget.max_operations and !timeExpired(started, io, budget.max_work_ns)) {
            var pass_progressed = false;
            for (self.ordered_scratch.items) |runtime| {
                if (report.operations >= budget.max_operations or timeExpired(started, io, budget.max_work_ns)) break;
                if (!self.runnable(runtime)) continue;
                if (runtime.last_error_update == self.update_generation) continue;
                const progressed = self.stepRegion(world, runtime, &report, budget) catch |err| {
                    // Allocation failures can leave the operation unable to record or roll back
                    // its state, so they remain update-wide. Other callback/provider errors are
                    // isolated to this region and independent regions keep making progress.
                    if (err == error.OutOfMemory) return err;
                    runtime.last_error_update = self.update_generation;
                    if (runtime.failure == null) {
                        runtime.failure = .{ .stage = stageForState(runtime.state), .error_name = @errorName(err) };
                    }
                    if (first_region_error == null) first_region_error = err;
                    continue;
                };
                if (progressed) pass_progressed = true;
            }
            if (!pass_progressed) break;
        }
        report.elapsed_ns = elapsedNs(started, io);
        if (first_region_error) |err| return err;
        return report;
    }

    fn ensureDespawnObserver(self: *CellStreamer, world: *engine.World) !void {
        if (self.observer_world) |registered_world| {
            if (registered_world != world) return error.WorldChanged;
            return;
        }
        const id = try world.addDespawnObserver(onEntityDespawn, self);
        self.observer_world = world;
        self.despawn_observer_id = id;
    }

    fn onEntityDespawn(user_data: ?*anyopaque, entity: engine.EntityHandle) void {
        const self: *CellStreamer = @ptrCast(@alignCast(user_data.?));
        var regions = self.regions.valueIterator();
        while (regions.next()) |runtime_ptr| {
            const runtime = runtime_ptr.*;
            for (runtime.handles[0..runtime.spawned_count]) |*owned| {
                if (owned.* != entity) continue;
                owned.* = engine.EntityHandle.invalid;
                self.owned_entity_count -= 1;
                if (runtime.state == .activating or runtime.state == .failed or runtime.state == .cancelled) {
                    self.staged_entity_count -= 1;
                }
                return;
            }
        }
    }

    /// Returns true when the source region's portal destination is active and transition-ready.
    pub fn portalReady(self: *const CellStreamer, source: RegionId, portal_id: RegionId) bool {
        const source_runtime = self.regions.get(source) orelse return false;
        if (source_runtime.state != .active) return false;
        for (source_runtime.definition.value.portals) |portal| if (portal.id == portal_id) {
            const target = self.regions.get(portal.target_region) orelse return false;
            return target.state == .active;
        };
        return false;
    }

    /// Begins loading the target of an authored portal for destination preloading.
    pub fn requestPortalDestination(self: *CellStreamer, source: RegionId, portal_id: RegionId) !PreparationToken {
        const runtime = self.regions.get(source) orelse return error.UnknownRegion;
        for (runtime.definition.value.portals) |portal| if (portal.id == portal_id) {
            const target = self.regions.get(portal.target_region) orelse return error.UnknownPortalRegion;
            return switch (target.state) {
                .preparing, .ready, .activating, .active => .{ .region_id = portal.target_region, .generation = target.generation },
                .unloaded, .failed, .cancelled => try self.requestRegion(portal.target_region),
                .deactivating, .unloading => error.RegionUnloading,
            };
        };
        return error.UnknownPortal;
    }

    /// Changes an active region's simulation tier without changing its visibility.
    pub fn setSimulationTier(self: *CellStreamer, id: RegionId, tier: SimulationTier, reduced_interval_ms: u64) !void {
        const runtime = self.regions.get(id) orelse return error.UnknownRegion;
        if (runtime.state != .active) return error.RegionNotActive;
        if (tier == .reduced and reduced_interval_ms == 0) return error.InvalidSimulationInterval;
        if (tier != .full and self.hooks.simulation_tick_fn == null) return error.SimulationHandlerMissing;
        runtime.simulation = .{ .tier = tier, .reduced_interval_ms = reduced_interval_ms };
        if (runtime.state == .active) runtime.simulation_time_ms = self.game_clock_ms;
    }

    /// Advances deterministic game time for reduced and abstract regions. Call only while the
    /// game clock advances; pause behavior is therefore independent of wall-clock time.
    pub fn advanceGameTime(self: *CellStreamer, now_ms: u64) !void {
        if (now_ms < self.game_clock_ms) return error.GameClockRewind;
        var ids: std.ArrayList(RegionId) = .empty;
        defer ids.deinit(self.allocator);
        try ids.ensureTotalCapacity(self.allocator, @intCast(self.regions.count()));
        var it = self.regions.keyIterator();
        while (it.next()) |id| ids.appendAssumeCapacity(id.*);
        std.mem.sort(RegionId, ids.items, {}, std.sort.asc(RegionId));
        for (ids.items) |id| {
            const runtime = self.regions.get(id).?;
            const policy = runtime.simulation;
            if (policy.tier == .full) continue;
            if (policy.tier == .reduced and runtime.state != .active) continue;
            if (policy.tier == .abstract and runtime.state != .active and runtime.state != .unloaded) continue;
            if (now_ms < runtime.simulation_time_ms) return error.RegionClockAhead;
            const elapsed = now_ms - runtime.simulation_time_ms;
            if (elapsed == 0) continue;
            if (policy.tier == .reduced and elapsed < policy.reduced_interval_ms) continue;
            const tick = self.hooks.simulation_tick_fn orelse return error.SimulationHandlerMissing;
            try tick(self.hooks.context, id, policy.tier, elapsed);
            runtime.simulation_time_ms = now_ms;
        }
        self.game_clock_ms = now_ms;
    }

    /// Replaces the game-owned payload retained for an unloaded or resident region.
    pub fn setRegionState(self: *CellStreamer, id: RegionId, schema_version: u32, payload: []const u8) !void {
        if (schema_version == 0) return error.InvalidRegionState;
        const runtime = self.regions.get(id) orelse return error.UnknownRegion;
        const copy = try self.allocator.dupe(u8, payload);
        if (runtime.state_payload) |old| self.allocator.free(old);
        runtime.state_payload = copy;
        runtime.state_schema_version = schema_version;
    }

    /// Returns a borrowed saved-state view for active preparation or save collection.
    pub fn regionState(self: *const CellStreamer, id: RegionId) ?RegionStateSnapshotView {
        const runtime = self.regions.get(id) orelse return null;
        return .{
            .id = id,
            .schema_version = runtime.state_schema_version,
            .payload = runtime.state_payload orelse &.{},
            .simulation_time_ms = runtime.simulation_time_ms,
        };
    }

    /// Copies retained game state in ascending region-ID order for one deterministic save generation.
    pub fn exportRegionStates(self: *const CellStreamer, allocator: std.mem.Allocator) ![]RegionStateSnapshot {
        var snapshots: std.ArrayList(RegionStateSnapshot) = .empty;
        errdefer {
            for (snapshots.items) |snapshot| allocator.free(snapshot.payload);
            snapshots.deinit(allocator);
        }
        var it = self.regions.iterator();
        while (it.next()) |entry| {
            const runtime = entry.value_ptr.*;
            try snapshots.append(allocator, .{
                .id = entry.key_ptr.*,
                .schema_version = runtime.state_schema_version,
                .payload = try allocator.dupe(u8, runtime.state_payload orelse &.{}),
                .simulation_time_ms = runtime.simulation_time_ms,
            });
        }
        std.mem.sort(RegionStateSnapshot, snapshots.items, {}, lessSnapshot);
        return snapshots.toOwnedSlice(allocator);
    }

    /// Frees snapshots returned by `exportRegionStates`.
    pub fn freeRegionStates(allocator: std.mem.Allocator, snapshots: []RegionStateSnapshot) void {
        for (snapshots) |snapshot| allocator.free(snapshot.payload);
        allocator.free(snapshots);
    }

    /// Restores an opaque game-owned region payload from a loaded save before region preparation.
    pub fn restoreRegionState(self: *CellStreamer, snapshot: RegionStateSnapshotView) !void {
        const runtime = self.regions.get(snapshot.id) orelse return error.UnknownRegion;
        if (runtime.state != .unloaded) return error.RegionAlreadyRequested;
        try self.setRegionState(snapshot.id, snapshot.schema_version, snapshot.payload);
        runtime.simulation_time_ms = snapshot.simulation_time_ms;
    }

    /// Moves a live entity between active regions without respawning it or changing its GUID.
    pub fn transferEntity(self: *CellStreamer, world: *engine.World, entity: engine.EntityHandle, source: RegionId, target: RegionId) !void {
        if (source == target) return error.SameRegionTransfer;
        const from = self.regions.get(source) orelse return error.UnknownRegion;
        const to = self.regions.get(target) orelse return error.UnknownRegion;
        if (from.state != .active or to.state != .active) return error.RegionNotActive;
        const index = findHandle(from.handles, entity) orelse return error.EntityNotOwnedByRegion;
        if (!world.isVisible(entity)) return error.InvalidEntity;
        const next_len = try std.math.add(usize, to.handles.len, 1);
        const next_handles = try self.allocator.alloc(engine.EntityHandle, next_len);
        errdefer self.allocator.free(next_handles);
        @memcpy(next_handles[0..to.handles.len], to.handles);
        next_handles[to.handles.len] = entity;
        const from_len = from.handles.len - 1;
        var remaining_handles: []engine.EntityHandle = &.{};
        if (from_len > 0) {
            remaining_handles = try self.allocator.alloc(engine.EntityHandle, from_len);
            errdefer self.allocator.free(remaining_handles);
            @memcpy(remaining_handles[0..index], from.handles[0..index]);
            @memcpy(remaining_handles[index..], from.handles[index + 1 ..]);
        }
        try world.setVisibilityGate(entity, &to.gate);
        if (to.handles.len > 0) self.allocator.free(to.handles);
        to.handles = next_handles;
        if (from.handles.len > 0) self.allocator.free(from.handles);
        from.handles = remaining_handles;
    }

    /// Detaches a persistent player or global entity from region ownership without despawning it.
    pub fn detachPersistentEntity(self: *CellStreamer, world: *engine.World, entity: engine.EntityHandle, region_id: RegionId) !void {
        const runtime = self.regions.get(region_id) orelse return error.UnknownRegion;
        if (runtime.state != .active) return error.RegionNotActive;
        const index = findHandle(runtime.handles, entity) orelse return error.EntityNotOwnedByRegion;
        const remaining_len = runtime.handles.len - 1;
        var remaining_handles: []engine.EntityHandle = &.{};
        if (remaining_len > 0) {
            remaining_handles = try self.allocator.alloc(engine.EntityHandle, remaining_len);
            errdefer self.allocator.free(remaining_handles);
            @memcpy(remaining_handles[0..index], runtime.handles[0..index]);
            @memcpy(remaining_handles[index..], runtime.handles[index + 1 ..]);
        }
        try world.setVisibilityGate(entity, null);
        if (runtime.handles.len > 0) self.allocator.free(runtime.handles);
        runtime.handles = remaining_handles;
        self.owned_entity_count -= 1;
    }

    /// Starts shutdown by invalidating pending worker generations and deactivating active regions.
    /// Keep calling `update` and acknowledge/cancel worker completions until `isShutdownComplete`.
    pub fn beginShutdown(self: *CellStreamer) !void {
        if (self.shutting_down) return;
        self.shutting_down = true;
        var it = self.regions.iterator();
        while (it.next()) |entry| {
            const runtime = entry.value_ptr.*;
            switch (runtime.state) {
                .preparing => _ = try self.cancelRegion(entry.key_ptr.*),
                .ready => _ = try self.cancelRegion(entry.key_ptr.*),
                .activating => self.failActivation(runtime, error.Cancelled, .cancelled),
                .active => self.setState(runtime, .deactivating),
                else => {},
            }
        }
    }

    /// Returns whether shutdown has no active regions, staged entities, or outstanding workers.
    pub fn isShutdownComplete(self: *const CellStreamer) bool {
        if (!self.shutting_down or self.owned_entity_count != 0 or self.staged_entity_count != 0 or self.reserved_staged_entities != 0) return false;
        var it = self.regions.valueIterator();
        while (it.next()) |runtime_ptr| {
            const runtime = runtime_ptr.*;
            if (runtime.preparation_in_flight != null or runtime.assets_retained or runtime.handles.len != 0 or runtime.plan != null) return false;
            if (runtime.state != .unloaded and runtime.state != .failed and runtime.state != .cancelled) return false;
        }
        return true;
    }

    fn stepRegion(self: *CellStreamer, world: *engine.World, runtime: *RegionRuntime, report: *UpdateReport, budget: UpdateBudget) !bool {
        switch (runtime.state) {
            .ready => {
                if (!self.dependenciesActive(runtime)) return false;
                if (self.hooks.dependencies_ready_fn) |ready| {
                    const dependencies_ready = ready(self.hooks.context, &runtime.definition.value) catch |err| {
                        self.failActivationAtStage(runtime, err, .failed, .dependencies);
                        return err;
                    };
                    if (!dependencies_ready) return false;
                }
                const plan = if (runtime.plan) |*prepared| prepared else return error.MissingPreparedPlan;
                const resident_and_reserved = std.math.add(usize, self.owned_entity_count, self.reserved_owned_entities) catch return error.EntityCapacityExceeded;
                const ownership_total = std.math.add(usize, resident_and_reserved, plan.entities.len) catch return error.EntityCapacityExceeded;
                if (ownership_total > self.options.max_owned_entities) return false;
                runtime.handles = try self.allocator.alloc(engine.EntityHandle, plan.entities.len);
                runtime.owned_reservation = plan.entities.len;
                self.reserved_owned_entities += runtime.owned_reservation;
                runtime.spawned_count = 0;
                runtime.rollback_cursor = 0;
                runtime.activation_hook_finished = false;
                runtime.participant_entered = false;
                runtime.participants_deactivated = false;
                runtime.link_cursor = if (runtime.opts.link == null and !prefab_mod.hasLinks(plan.entities, runtime.opts)) plan.entities.len else 0;
                self.setState(runtime, .activating);
                report.operations += 1;
                report.state_transitions += 1;
                return true;
            },
            .activating => {
                const plan = if (runtime.plan) |*prepared| prepared else return error.MissingPreparedPlan;
                if (runtime.spawned_count < plan.entities.len) {
                    if (report.spawned_entities + report.despawned_entities >= budget.max_entities) return false;
                    const handle = try world.spawnGated(&runtime.gate);
                    const index = runtime.spawned_count;
                    runtime.handles[index] = handle;
                    runtime.spawned_count += 1;
                    self.owned_entity_count += 1;
                    runtime.staged_reservation -= 1;
                    self.reserved_staged_entities -= 1;
                    self.staged_entity_count += 1;
                    report.spawned_entities += 1;
                    report.operations += 1;
                    const prepared = plan.entities[index];
                    for (prepared.components) |component| {
                        const type_id = world.registerComponentDesc(.{
                            .name = component.name,
                            .size = component.size,
                            .alignment = 16,
                            .schema_version = 1,
                        }) catch |err| {
                            self.failActivation(runtime, err, .failed);
                            return err;
                        };
                        world.setRaw(handle, type_id, component.bytes) catch |err| {
                            self.failActivation(runtime, err, .failed);
                            return err;
                        };
                    }
                    return true;
                }
                if (runtime.link_cursor < plan.entities.len) {
                    const index = runtime.link_cursor;
                    const prepared = plan.entities[index];
                    var parent_handle: ?engine.EntityHandle = null;
                    if (prepared.parent) |parent| {
                        const parent_index: usize = @intCast(parent);
                        if (parent_index >= runtime.spawned_count) {
                            self.failActivation(runtime, error.InvalidPreparedPlan, .failed);
                            return error.InvalidPreparedPlan;
                        }
                        parent_handle = runtime.handles[parent_index];
                    }
                    // Same link owner as `prefab.instantiate`: the World's ChildOf relation unless a custom link is set.
                    prefab_mod.linkChild(runtime.opts, world, runtime.handles[index], parent_handle) catch |err| {
                        self.failActivation(runtime, err, .failed);
                        return err;
                    };
                    runtime.link_cursor += 1;
                    report.operations += 1;
                    return true;
                }
                if (!runtime.activation_hook_finished) {
                    runtime.activation_hook_finished = true;
                    if (self.hooks.activate_fn) |activate| {
                        runtime.participant_entered = true;
                        activate(self.hooks.context, world, &runtime.definition.value, runtime.handles[0..runtime.spawned_count]) catch |err| {
                            self.failActivation(runtime, err, .failed);
                            return err;
                        };
                    }
                    report.operations += 1;
                    return true;
                }
                _ = world.resolvePendingEntityReferencesForGate(&runtime.gate) catch |err| {
                    self.failActivation(runtime, err, .failed);
                    return err;
                };
                runtime.gate.setActive(true);
                self.staged_entity_count -= runtime.spawned_count;
                self.reserved_staged_entities -= runtime.staged_reservation;
                runtime.staged_reservation = 0;
                self.reserved_owned_entities -= runtime.owned_reservation;
                runtime.owned_reservation = 0;
                runtime.state_captured = false;
                if (runtime.simulation.tier != .abstract) runtime.simulation_time_ms = self.game_clock_ms;
                if (runtime.plan) |*owned_plan| owned_plan.deinit();
                runtime.plan = null;
                self.setState(runtime, .active);
                report.operations += 1;
                report.state_transitions += 1;
                return true;
            },
            .deactivating => {
                if (self.hasResidentDependents(runtime.definition.value.id)) return false;
                runtime.gate.setActive(false);
                const region_handles = runtime.handles[0..runtime.handles.len];
                if (!runtime.participants_deactivated) {
                    if (self.hooks.deactivate_fn) |deactivate| deactivate(self.hooks.context, world, &runtime.definition.value, region_handles) catch |err| {
                        runtime.failure = .{ .stage = .deactivation, .error_name = @errorName(err) };
                        return err;
                    };
                    runtime.participant_entered = false;
                    runtime.participants_deactivated = true;
                    report.operations += 1;
                    return true;
                }
                if (!runtime.state_captured) {
                    if (self.hooks.capture_state_fn) |capture| {
                        const payload = capture(self.hooks.context, self.allocator, world, &runtime.definition.value, region_handles) catch |err| {
                            runtime.failure = .{ .stage = .capture, .error_name = @errorName(err) };
                            return err;
                        };
                        if (payload) |owned| {
                            if (runtime.state_payload) |old| self.allocator.free(old);
                            runtime.state_payload = owned;
                        }
                    }
                    runtime.state_captured = true;
                    report.operations += 1;
                    return true;
                }
                runtime.unload_cursor = runtime.handles.len;
                runtime.failure = null;
                self.setState(runtime, .unloading);
                report.operations += 1;
                report.state_transitions += 1;
                return true;
            },
            .unloading => {
                if (runtime.unload_cursor > 0) {
                    if (report.spawned_entities + report.despawned_entities >= budget.max_entities) return false;
                    const index = runtime.unload_cursor - 1;
                    const handle = runtime.handles[index];
                    const alive = world.despawn(handle) catch |err| {
                        runtime.failure = .{ .stage = .unload, .error_name = @errorName(err) };
                        return err;
                    };
                    if (alive) {
                        report.despawned_entities += 1;
                    }
                    runtime.unload_cursor = index;
                    report.operations += 1;
                    return true;
                }
                self.releaseAssets(runtime);
                if (runtime.handles.len > 0) self.allocator.free(runtime.handles);
                runtime.handles = &.{};
                runtime.spawned_count = 0;
                runtime.participants_deactivated = false;
                runtime.state_captured = false;
                runtime.activation_hook_finished = false;
                self.setState(runtime, .unloaded);
                report.operations += 1;
                report.state_transitions += 1;
                return true;
            },
            .failed, .cancelled => return self.cleanupTerminal(world, runtime, report, budget),
            else => return false,
        }
    }

    fn cleanupTerminal(self: *CellStreamer, world: *engine.World, runtime: *RegionRuntime, report: *UpdateReport, budget: UpdateBudget) !bool {
        runtime.gate.setActive(false);
        if (runtime.preparation_in_flight != null) return false;
        if (runtime.participant_entered and !runtime.participants_deactivated) {
            if (self.hooks.deactivate_fn) |deactivate| deactivate(self.hooks.context, world, &runtime.definition.value, runtime.handles[0..runtime.spawned_count]) catch |err| {
                runtime.failure = .{ .stage = .deactivation, .error_name = @errorName(err) };
                return err;
            };
            runtime.participant_entered = false;
            runtime.participants_deactivated = true;
            report.operations += 1;
            return true;
        }
        if (runtime.rollback_cursor > 0) {
            if (report.spawned_entities + report.despawned_entities >= budget.max_entities) return false;
            const index = runtime.rollback_cursor - 1;
            const handle = runtime.handles[index];
            const alive = world.despawn(handle) catch |err| {
                runtime.failure = .{ .stage = .unload, .error_name = @errorName(err) };
                return err;
            };
            if (alive) {
                report.despawned_entities += 1;
            }
            runtime.rollback_cursor = index;
            report.operations += 1;
            return true;
        }
        if (runtime.spawned_count != 0) runtime.spawned_count = 0;
        if (runtime.staged_reservation != 0) {
            self.reserved_staged_entities -= runtime.staged_reservation;
            runtime.staged_reservation = 0;
        }
        if (runtime.owned_reservation != 0) {
            self.reserved_owned_entities -= runtime.owned_reservation;
            runtime.owned_reservation = 0;
        }
        if (runtime.plan) |*plan| plan.deinit();
        runtime.plan = null;
        if (runtime.handles.len > 0) self.allocator.free(runtime.handles);
        runtime.handles = &.{};
        runtime.link_cursor = 0;
        runtime.activation_hook_finished = false;
        runtime.participants_deactivated = false;
        self.releaseAssets(runtime);
        return true;
    }

    fn runnable(self: *const CellStreamer, runtime: *const RegionRuntime) bool {
        return switch (runtime.state) {
            .ready => self.dependenciesActive(runtime),
            .activating, .deactivating, .unloading => true,
            .failed, .cancelled => runtime.preparation_in_flight == null and (runtime.spawned_count != 0 or runtime.plan != null or runtime.handles.len != 0 or runtime.assets_retained),
            else => false,
        };
    }

    fn dependenciesActive(self: *const CellStreamer, runtime: *const RegionRuntime) bool {
        for (runtime.definition.value.dependencies) |id| {
            const dependency = self.regions.get(id) orelse return false;
            if (dependency.state != .active) return false;
        }
        return true;
    }

    fn hasResidentDependents(self: *const CellStreamer, id: RegionId) bool {
        var it = self.regions.valueIterator();
        while (it.next()) |runtime_ptr| {
            const dependent = runtime_ptr.*;
            if (dependent.definition.value.id == id or !containsRegion(dependent.definition.value.dependencies, id)) continue;
            if (dependent.state == .unloaded) continue;
            if ((dependent.state == .failed or dependent.state == .cancelled) and
                dependent.preparation_in_flight == null and !dependent.assets_retained and
                dependent.plan == null and dependent.handles.len == 0 and
                dependent.staged_reservation == 0 and dependent.owned_reservation == 0 and
                !dependent.participant_entered) continue;
            return true;
        }
        return false;
    }

    fn validateDependencyTree(self: *const CellStreamer, id: RegionId) !void {
        var definition_it = self.regions.valueIterator();
        while (definition_it.next()) |source| {
            for (source.*.definition.value.portals) |portal| {
                const target = self.regions.get(portal.target_region) orelse return error.UnknownPortalRegion;
                if (!containsAnchor(target.definition.value.spawn_anchors, portal.target_anchor)) return error.UnknownPortalAnchor;
            }
        }
        const Color = enum { visiting, visited };
        const Frame = struct { id: RegionId, next_dependency: usize = 0 };
        var colors: std.AutoHashMapUnmanaged(RegionId, Color) = .empty;
        defer colors.deinit(self.allocator);
        try colors.ensureTotalCapacity(self.allocator, @intCast(self.regions.count()));
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.allocator);
        try stack.ensureTotalCapacity(self.allocator, @intCast(self.regions.count()));

        if (self.regions.get(id) == null) return error.UnknownRegion;
        colors.putAssumeCapacity(id, .visiting);
        stack.appendAssumeCapacity(.{ .id = id });
        while (stack.items.len > 0) {
            const frame = &stack.items[stack.items.len - 1];
            const runtime = self.regions.get(frame.id) orelse return error.UnknownRegionDependency;
            const dependencies = runtime.definition.value.dependencies;
            if (frame.next_dependency == dependencies.len) {
                colors.getPtr(frame.id).?.* = .visited;
                _ = stack.pop();
                continue;
            }

            const dependency = dependencies[frame.next_dependency];
            frame.next_dependency += 1;
            if (self.regions.get(dependency) == null) return error.UnknownRegionDependency;
            switch (colors.get(dependency) orelse {
                colors.putAssumeCapacity(dependency, .visiting);
                stack.appendAssumeCapacity(.{ .id = dependency });
                continue;
            }) {
                .visiting => return error.RegionDependencyCycle,
                .visited => {},
            }
        }
    }

    fn failActivation(self: *CellStreamer, runtime: *RegionRuntime, err: anyerror, terminal: RegionState) void {
        self.failActivationAtStage(runtime, err, terminal, .activation);
    }

    fn failActivationAtStage(self: *CellStreamer, runtime: *RegionRuntime, err: anyerror, terminal: RegionState, stage: RegionFailureStage) void {
        runtime.gate.setActive(false);
        runtime.failure = .{ .stage = stage, .error_name = @errorName(err) };
        runtime.rollback_cursor = runtime.spawned_count;
        self.setState(runtime, terminal);
    }

    fn releaseAssets(self: *CellStreamer, runtime: *RegionRuntime) void {
        if (!runtime.assets_retained) return;
        if (self.hooks.release_fn) |release| release(self.hooks.context, &runtime.definition.value);
        runtime.assets_retained = false;
    }

    fn setState(self: *CellStreamer, runtime: *RegionRuntime, next: RegionState) void {
        if (runtime.state == next) return;
        const previous = runtime.state;
        runtime.state = next;
        if (self.hooks.state_changed_fn) |changed| changed(self.hooks.context, runtime.definition.value.id, previous, next);
    }
};

/// Borrowed view of saved state.
pub const RegionStateSnapshotView = struct {
    id: RegionId,
    schema_version: u32,
    payload: []const u8,
    /// Last successfully processed abstract-simulation game time.
    simulation_time_ms: u64,
};

fn containsRegion(regions: []const RegionId, id: RegionId) bool {
    for (regions) |region| if (region == id) return true;
    return false;
}

fn lessSnapshot(_: void, left: RegionStateSnapshot, right: RegionStateSnapshot) bool {
    return left.id < right.id;
}

fn validateDefinition(definition: RegionDefinition) !void {
    if (definition.id == 0 or definition.scene_uri.len == 0) return error.InvalidRegionDefinition;
    if (definition.simulation.tier == .reduced and definition.simulation.reduced_interval_ms == 0) return error.InvalidSimulationInterval;
    if (definition.bounds) |bounds| for (0..3) |axis| {
        if (!std.math.isFinite(bounds.min[axis]) or !std.math.isFinite(bounds.max[axis]) or bounds.min[axis] > bounds.max[axis]) return error.InvalidRegionBounds;
    };
    for (definition.dependencies, 0..) |dependency, index| {
        if (dependency == 0 or dependency == definition.id) return error.InvalidRegionDependency;
        for (definition.dependencies[0..index]) |previous| if (previous == dependency) return error.DuplicateRegionDependency;
    }
    for (definition.spawn_anchors, 0..) |anchor, index| {
        if (anchor.id == 0) return error.InvalidSpawnAnchor;
        for (definition.spawn_anchors[0..index]) |previous| if (previous.id == anchor.id) return error.DuplicateSpawnAnchor;
        for (anchor.position) |value| if (!std.math.isFinite(value)) return error.InvalidSpawnAnchor;
        for (anchor.rotation_xyzw) |value| if (!std.math.isFinite(value)) return error.InvalidSpawnAnchor;
    }
    for (definition.portals, 0..) |portal, index| {
        if (portal.id == 0 or portal.target_region == 0 or portal.source_anchor == 0 or portal.target_anchor == 0) return error.InvalidRegionPortal;
        if (!containsAnchor(definition.spawn_anchors, portal.source_anchor)) return error.UnknownPortalAnchor;
        for (definition.portals[0..index]) |previous| if (previous.id == portal.id) return error.DuplicateRegionPortal;
    }
    for (definition.asset_uris) |uri| if (uri.len == 0) return error.InvalidAssetUri;
    for (definition.nav_asset_uris) |uri| if (uri.len == 0) return error.InvalidNavigationAssetUri;
}

fn containsAnchor(anchors: []const SpawnAnchor, id: RegionId) bool {
    for (anchors) |anchor| if (anchor.id == id) return true;
    return false;
}

fn findHandle(handles: []const engine.EntityHandle, target: engine.EntityHandle) ?usize {
    for (handles, 0..) |handle, index| if (std.meta.eql(handle, target)) return index;
    return null;
}

fn workRank(state: RegionState) u8 {
    return switch (state) {
        .failed, .cancelled => 0,
        .deactivating, .unloading => 1,
        .activating => 2,
        .ready => 3,
        else => 4,
    };
}

fn lessRuntime(_: void, left: *CellStreamer.RegionRuntime, right: *CellStreamer.RegionRuntime) bool {
    const left_rank = workRank(left.state);
    const right_rank = workRank(right.state);
    if (left_rank != right_rank) return left_rank < right_rank;
    if (left.definition.value.load_priority != right.definition.value.load_priority) return left.definition.value.load_priority > right.definition.value.load_priority;
    if (left.sequence != right.sequence) return left.sequence < right.sequence;
    return left.definition.value.id < right.definition.value.id;
}

fn elapsedNs(start: anytype, io: std.Io) u64 {
    const elapsed = start.durationTo(std.Io.Clock.now(.awake, io)).nanoseconds;
    return if (elapsed <= 0) 0 else @intCast(elapsed);
}

fn timeExpired(start: anytype, io: std.Io, budget_ns: u64) bool {
    return budget_ns != 0 and elapsedNs(start, io) >= budget_ns;
}
