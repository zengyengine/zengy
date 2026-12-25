//! Animation service, public system sets, playback advancement, and ECS target application.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const GlobalTransform3D = scene.incremental.GlobalTransform3D;
const clip_mod = @import("clip.zig");
const player_mod = @import("player.zig");
const pose_mod = @import("pose.zig");
const state_machine_mod = @import("state_machine.zig");
const assets_mod = @import("assets.zig");
const root_motion_mod = @import("root_motion.zig");
const parameters_mod = @import("parameters.zig");
const blend_space_mod = @import("blend_space.zig");
const layers_mod = @import("layers.zig");
const graph_instance_mod = @import("graph/instance.zig");
const graph_builtins = @import("graph/builtins.zig");
const graph_asset_mod = @import("graph/asset.zig");
const graph_format = @import("graph/format.zig");
const graph_compiler = @import("graph/compiler.zig");
const graph_node_registry = @import("graph/node_registry.zig");

pub const SetAdvance = engine.scheduler.SystemSet("animation.advance");
pub const SetApply = engine.scheduler.SystemSet("animation.apply");

/// Stable key assigned to a registered graph instance. A graph instance is bound to one Animator entity on first use.
pub const GraphHandle = u64;

const GraphEntry = struct {
    instance: *graph_instance_mod.GraphInstance,
    /// Animator entity this instance is bound to, or `null` before its first use.
    owner_entity: ?u64 = null,
    /// `true` when the instance belongs to `owner_entity`'s Animator and is released with it.
    animator_owned: bool = false,
    generation: u64 = 1,
};

/// Why the graph of an Animator was skipped on its last advance; see `AnimationService.graphFailure`.
pub const GraphFailure = struct {
    /// `Animator.graph_handle` at that advance.
    handle: GraphHandle,
    /// For example `UnknownGraphHandle`, `GraphHandleAlreadyBound` or an evaluation error of the graph.
    err: anyerror,
};

/// Event payload posted to `EventBus` under `"animation.event"` when a clip event is crossed.
pub const AnimationEventPayload = struct {
    player: engine.EntityHandle,
    clip_id: u64,
    time_s: f32,
    weight: f32,
};

/// Payload posted as `animation.graph_state_transition` after automatic graph evaluation. The optional transition
/// details identify the exact controller transition selected on that tick; they remain empty for externally
/// changed Animator states that did not come from a controller transition.
pub const GraphStateTransitionEventPayload = struct {
    animator: engine.EntityHandle,
    layer: u8,
    from_state: u32,
    to_state: u32,
    has_transition: bool = false,
    /// Controller transition index, or `maxInt(u32)` if the selected index does not fit.
    transition_index: u32 = std.math.maxInt(u32),
    /// Configured duration in seconds; zero means an immediate switch.
    transition_duration_s: f32 = 0,
    transition_mode: state_machine_mod.TransitionMode = .crossfade,
};

/// Fallback payload posted for graph clip markers without a user payload.
pub const GraphClipMarkerEventPayload = struct {
    animator: engine.EntityHandle,
    node_hash: u64,
    clip_hash: u64,
    time_s: f32,
};

/// Payload posted as `animation.graph_signal` when a graph event node sees a rising edge.
pub const GraphSignalEventPayload = struct {
    animator: engine.EntityHandle,
    event_id: u32,
    time_s: f64,
    node_hash: u64,
};

const TargetGatherEntry = struct {
    entity: engine.EntityHandle,
    target_id: clip_mod.TargetId,
    rest_pose: pose_mod.BonePose,
};

/// Persistent O(1) skeleton target binding table stored per `AnimatorRuntime`.
pub const SkeletonBinding = struct {
    target_map: std.AutoHashMapUnmanaged(clip_mod.TargetId, usize) = .empty,
    entities: std.ArrayList(engine.EntityHandle) = .empty,
    target_ids: std.ArrayList(clip_mod.TargetId) = .empty,
    rest_poses: std.ArrayList(pose_mod.BonePose) = .empty,
    topo_order: std.ArrayListUnmanaged(usize) = .empty,
    parent_entities: std.ArrayListUnmanaged(?engine.EntityHandle) = .empty,

    /// Releases all maps and lists backing this `SkeletonBinding`.
    pub fn deinit(self: *SkeletonBinding, allocator: std.mem.Allocator) void {
        self.target_map.deinit(allocator);
        self.entities.deinit(allocator);
        self.target_ids.deinit(allocator);
        self.rest_poses.deinit(allocator);
        self.topo_order.deinit(allocator);
        self.parent_entities.deinit(allocator);
    }

    /// Looks up the bone slot index for `target_id` in O(1), or returns `null` if unbound.
    pub fn findBone(self: *const SkeletonBinding, target_id: clip_mod.TargetId) ?usize {
        return self.target_map.get(target_id);
    }
};

/// Host-facing animation registry (`engine.animation/1`) owning registered `AnimationClip`s,
/// `AnimationControllerAsset`s, and per-entity `AnimatorRuntime` evaluation state.
pub const AnimationService = struct {
    const ClipEntry = struct {
        clip: clip_mod.AnimationClip,
        ref_count: u32 = 1,
    };

    const ControllerEntry = struct {
        arena: *std.heap.ArenaAllocator,
        asset: assets_mod.AnimationControllerAsset,
        retained_clips: []u64,
        ref_count: u32 = 1,
    };

    /// Per-entity runtime pose buffers, skeleton binding, and layer transition state for `Animator` evaluation.
    pub const AnimatorRuntime = struct {
        pose_buffer: pose_mod.PoseBuffer,
        layer_pose: pose_mod.PoseBuffer,
        from_pose: pose_mod.PoseBuffer,
        to_pose: pose_mod.PoseBuffer,
        blend_pose_a: pose_mod.PoseBuffer,
        blend_pose_b: pose_mod.PoseBuffer,
        interrupted_poses: [assets_mod.Animator.MAX_LAYERS]?pose_mod.PoseBuffer = @splat(null),
        has_interrupted_pose: [assets_mod.Animator.MAX_LAYERS]bool = @splat(false),
        binding: SkeletonBinding = .{},
        initialized_controller_id: u64 = 0,
        root_extractors: [assets_mod.Animator.MAX_LAYERS]root_motion_mod.RootMotionExtractor = @splat(.{}),
        /// Root bone that `root_extractors[0]` tracked on the last advance (`0` when root motion was not
        /// extracted). A different value resets the extractor so it never differences two bones, or a pose
        /// from before a pause in extraction.
        root_extractor_target: clip_mod.TargetId = 0,
        /// Failure of the graph on the last advance, or `null` when it ran or the Animator has none.
        graph_failure: ?GraphFailure = null,
        /// Graph handle and generation of the last logged failure, so a persistent failure is logged once.
        logged_graph_failure: ?struct { handle: GraphHandle, generation: u64 } = null,

        /// Initializes an empty `AnimatorRuntime` with pose buffers backed by `allocator`.
        pub fn init(allocator: std.mem.Allocator) AnimatorRuntime {
            return .{
                .pose_buffer = .{ .allocator = allocator },
                .layer_pose = .{ .allocator = allocator },
                .from_pose = .{ .allocator = allocator },
                .to_pose = .{ .allocator = allocator },
                .blend_pose_a = .{ .allocator = allocator },
                .blend_pose_b = .{ .allocator = allocator },
            };
        }

        /// Frees all pose buffers, interrupted-pose snapshots, and the skeleton binding.
        pub fn deinit(self: *AnimatorRuntime, allocator: std.mem.Allocator) void {
            self.pose_buffer.deinit();
            self.layer_pose.deinit();
            self.from_pose.deinit();
            self.to_pose.deinit();
            self.blend_pose_a.deinit();
            self.blend_pose_b.deinit();
            for (&self.interrupted_poses) |*ip| {
                if (ip.*) |*buf| {
                    buf.deinit();
                    ip.* = null;
                }
            }
            self.binding.deinit(allocator);
        }

        /// Resizes all working pose buffers to accommodate `count` bones.
        pub fn ensureBoneCount(self: *AnimatorRuntime, count: usize) !void {
            try self.pose_buffer.resize(count);
            try self.layer_pose.resize(count);
            try self.from_pose.resize(count);
            try self.to_pose.resize(count);
            try self.blend_pose_a.resize(count);
            try self.blend_pose_b.resize(count);
        }

        /// Saves a copy of `composite_pose` for `layer_idx` so an interrupted transition can blend smoothly from the current pose.
        pub fn snapshotInterruptedPose(
            self: *AnimatorRuntime,
            allocator: std.mem.Allocator,
            layer_idx: usize,
            composite_pose: *const pose_mod.PoseBuffer,
        ) !void {
            if (layer_idx >= assets_mod.Animator.MAX_LAYERS) return;
            if (self.interrupted_poses[layer_idx]) |*existing| {
                try existing.copyFrom(composite_pose);
            } else {
                var buf = try pose_mod.PoseBuffer.init(allocator, composite_pose.bone_count);
                errdefer buf.deinit();
                try buf.copyFrom(composite_pose);
                self.interrupted_poses[layer_idx] = buf;
            }
            self.has_interrupted_pose[layer_idx] = true;
        }
    };

    allocator: std.mem.Allocator,
    clips: std.AutoHashMapUnmanaged(u64, ClipEntry) = .empty,
    next_clip_id: u64 = 1,
    controllers: std.AutoHashMapUnmanaged(u64, ControllerEntry) = .empty,
    next_controller_id: u64 = 1,
    animator_runtimes: std.AutoHashMapUnmanaged(u64, AnimatorRuntime) = .empty,
    scratch_gather: std.AutoHashMapUnmanaged(u64, std.ArrayList(TargetGatherEntry)) = .empty,
    graph_instances: std.AutoHashMapUnmanaged(GraphHandle, GraphEntry) = .empty,
    next_graph_handle: GraphHandle = 1,
    /// Entities whose Animator was removed since the last advance. Reused; filled only when one was.
    removed_animators: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Extensible node descriptors used to validate and compile loaded graph assets.
    graph_nodes: graph_node_registry.NodeRegistry,
    plugin_node_lifetimes: std.AutoHashMapUnmanaged(u64, *graph_node_registry.NodeLifetime) = .empty,

    /// Initializes an empty `AnimationService` backed by `allocator`.
    pub fn init(allocator: std.mem.Allocator) AnimationService {
        return .{ .allocator = allocator, .graph_nodes = graph_node_registry.NodeRegistry.init(allocator) };
    }

    /// Registers one immutable graph node descriptor for graphs loaded through this service.
    /// Register nodes before loading graph assets. Errors: `graph_node_registry.RegisterError`.
    pub fn registerGraphNode(self: *AnimationService, descriptor: graph_node_registry.NodeDescriptor) graph_node_registry.RegisterError!u32 {
        return self.graph_nodes.register(descriptor);
    }

    /// Registers one immutable graph node descriptor owned by the plugin currently building or
    /// starting in `app`, binding automatic `NodeLifetime` revocation to that plugin's unload.
    ///
    /// When `descriptor.lifetime` is `null`, this service creates or reuses a per-owner
    /// `NodeLifetime` bound to `app`'s plugin cleanup hook so every node registered by that plugin
    /// is revoked automatically on plugin rollback or stop without invoking provider code.
    /// When `descriptor.lifetime` is non-null, that token is validated as active and bound to `app`.
    ///
    /// Errors: `NotBuildingPlugin`, `PluginRegistrationClosed`, and every `graph_node_registry.RegisterError`.
    /// On validation or registration failure no node is stored.
    pub fn registerPluginGraphNode(
        self: *AnimationService,
        app: *engine.App,
        descriptor: graph_node_registry.NodeDescriptor,
    ) !u32 {
        const owner_id = try app.requirePluginRegistrationOwner();
        try self.graph_nodes.validateDescriptor(descriptor);

        var owned = descriptor;
        if (owned.lifetime) |lifetime| {
            try lifetime.bindToPlugin(app);
        } else {
            owned.lifetime = try self.ensurePluginNodeLifetime(app, owner_id);
        }
        return self.graph_nodes.register(owned);
    }

    fn ensurePluginNodeLifetime(
        self: *AnimationService,
        app: *engine.App,
        owner_id: u64,
    ) !*graph_node_registry.NodeLifetime {
        if (self.plugin_node_lifetimes.get(owner_id)) |existing| {
            if (existing.isActive()) return existing;
        }
        try self.plugin_node_lifetimes.ensureUnusedCapacity(self.allocator, 1);
        const lifetime = try graph_node_registry.NodeLifetime.createForPlugin(self.allocator, app);
        if (self.plugin_node_lifetimes.fetchPutAssumeCapacity(owner_id, lifetime)) |old| {
            old.value.release();
        }
        return lifetime;
    }

    /// Loads a `.zanim` graph asset, compiles it, and returns a caller-owned graph instance.
    /// The asset service retains the decoded graph asset; the compiled plan owns its required data.
    /// The asset service must outlive the returned instance. Errors include asset source/loader errors,
    /// graph format/compile errors, `AssetTypeMismatch`, and `OutOfMemory`.
    pub fn loadGraphInstance(
        self: *AnimationService,
        comptime AssetsMod: type,
        asset_svc: *AssetsMod.AssetService,
        allocator: std.mem.Allocator,
        uri: []const u8,
        owner: u64,
    ) !graph_instance_mod.GraphInstance {
        const handle = try asset_svc.load(graph_asset_mod.AnimationGraphAsset, uri);
        const asset = asset_svc.getTyped(graph_asset_mod.AnimationGraphAsset, handle.raw) orelse return error.AssetTypeMismatch;
        const plan = try graph_compiler.compileGraph(allocator, &self.graph_nodes, asset, null);
        return graph_instance_mod.GraphInstance.init(allocator, asset_svc, owner, plan);
    }

    /// Loads and assigns a `.zanim` graph to an Animator in one operation.
    /// The entity must already have an Animator with no graph handle. The Animator owns the graph, as described at
    /// `assignGraphInstance`. The asset service must outlive the assigned graph instance and this AnimationService. Errors include `NoAnimator`,
    /// `AnimatorAlreadyHasGraph`, asset source/loader errors, graph format/compile errors and `OutOfMemory`.
    pub fn loadAndAssignGraph(
        self: *AnimationService,
        comptime AssetsMod: type,
        world: *engine.World,
        entity: engine.EntityHandle,
        asset_svc: *AssetsMod.AssetService,
        allocator: std.mem.Allocator,
        uri: []const u8,
        owner: u64,
    ) !GraphHandle {
        const animator = world.get(entity, assets_mod.Animator) orelse return error.NoAnimator;
        if (animator.graph_handle != null) return error.AnimatorAlreadyHasGraph;
        var instance = try self.loadGraphInstance(AssetsMod, asset_svc, allocator, uri, owner);
        errdefer _ = instance.deinit();
        return self.assignGraphInstance(world, entity, &instance);
    }

    /// Releases all animator runtimes, controller arenas, registered clips, and scratch gather buffers.
    pub fn deinit(self: *AnimationService) void {
        var git = self.graph_instances.valueIterator();
        while (git.next()) |entry| {
            _ = entry.instance.deinit();
            self.allocator.destroy(entry.instance);
        }
        self.graph_instances.deinit(self.allocator);
        self.removed_animators.deinit(self.allocator);

        var rit = self.animator_runtimes.valueIterator();
        while (rit.next()) |rt| rt.deinit(self.allocator);
        self.animator_runtimes.deinit(self.allocator);

        var cit = self.controllers.valueIterator();
        while (cit.next()) |ce| {
            for (ce.retained_clips) |cid| _ = self.releaseClip(cid);
            ce.arena.deinit();
            self.allocator.destroy(ce.arena);
        }
        self.controllers.deinit(self.allocator);

        var it = self.clips.valueIterator();
        while (it.next()) |e| e.clip.deinit();
        self.clips.deinit(self.allocator);

        var sit = self.scratch_gather.valueIterator();
        while (sit.next()) |list| list.deinit(self.allocator);
        self.scratch_gather.deinit(self.allocator);
        var lit = self.plugin_node_lifetimes.valueIterator();
        while (lit.next()) |lifetime| lifetime.*.release();
        self.plugin_node_lifetimes.deinit(self.allocator);
        self.graph_nodes.deinit();
    }

    /// Registers and takes ownership of one graph `instance`, returning its stable handle.
    /// Each handle may be bound to at most one Animator entity. On allocation failure `instance` stays caller-owned;
    /// on success it is invalidated and released with this service or `unregisterGraphInstance`.
    /// The handle belongs to the caller: storing it in `Animator.graph_handle` lends it, and removing that Animator only
    /// ends the binding, so the caller can attach it elsewhere or must unregister it. Use `assignGraphInstance` to give
    /// the graph to the Animator instead.
    /// The graph instance's AssetService must outlive this service. Errors: `OutOfMemory`, `GraphHandleCapacityExceeded`.
    pub fn registerGraphInstance(self: *AnimationService, instance: *graph_instance_mod.GraphInstance) !GraphHandle {
        if (self.next_graph_handle == 0 or self.next_graph_handle == std.math.maxInt(GraphHandle)) return error.GraphHandleCapacityExceeded;
        const holder = try self.allocator.create(graph_instance_mod.GraphInstance);
        errdefer self.allocator.destroy(holder);
        holder.* = instance.*;
        try self.graph_instances.put(self.allocator, self.next_graph_handle, .{ .instance = holder });
        const handle = self.next_graph_handle;
        self.next_graph_handle += 1;
        instance.* = undefined;
        return handle;
    }

    /// Registers `instance` and assigns it to an Animator in one operation. The instance remains caller-owned if
    /// `entity` has no Animator or already has a graph. This convenience installs a compiled instance; it does not
    /// resolve an asset reference or compile a graph asset.
    ///
    /// The Animator owns the graph: the next Animator advance after the component is removed or the entity is despawned
    /// releases it. Clearing or replacing `graph_handle` does not release it. The caller may release it earlier with
    /// `unregisterGraphInstance`. Handles are never reused, so unregistering a handle that was already released returns
    /// `UnknownGraphHandle` and does nothing.
    /// Errors: `NoAnimator`, `AnimatorAlreadyHasGraph`, and the errors of `registerGraphInstance`.
    pub fn assignGraphInstance(
        self: *AnimationService,
        world: *engine.World,
        entity: engine.EntityHandle,
        instance: *graph_instance_mod.GraphInstance,
    ) !GraphHandle {
        const animator = world.get(entity, assets_mod.Animator) orelse return error.NoAnimator;
        if (animator.graph_handle != null) return error.AnimatorAlreadyHasGraph;
        const handle = try self.registerGraphInstance(instance);
        const entry = self.graph_instances.getPtr(handle).?;
        entry.owner_entity = @bitCast(entity);
        entry.animator_owned = true;
        animator.graph_handle = handle;
        return handle;
    }

    /// Releases a registered graph instance. Clear the Animator's `graph_handle` before calling this.
    /// Errors: `UnknownGraphHandle`.
    pub fn unregisterGraphInstance(self: *AnimationService, handle: GraphHandle) error{UnknownGraphHandle}!void {
        const entry = self.graph_instances.fetchRemove(handle) orelse return error.UnknownGraphHandle;
        _ = entry.value.instance.deinit();
        self.allocator.destroy(entry.value.instance);
    }

    /// Ends the graph bindings of every entity in `removed_animators`: releases the graphs their Animators owned and
    /// unbinds the graphs the caller owns. An Animator that was added again keeps the graph its `graph_handle` names.
    fn releaseRemovedAnimatorGraphs(self: *AnimationService, world: *const engine.World) void {
        if (self.removed_animators.count() == 0) return;
        defer self.removed_animators.clearRetainingCapacity();
        var it = self.graph_instances.iterator();
        while (it.next()) |entry| {
            const key = entry.value_ptr.owner_entity orelse continue;
            if (!self.removed_animators.contains(key)) continue;
            if (world.getConst(@bitCast(key), assets_mod.Animator)) |animator| {
                if (animator.graph_handle == entry.key_ptr.*) continue;
            }
            if (!entry.value_ptr.animator_owned) {
                entry.value_ptr.owner_entity = null;
                continue;
            }
            _ = entry.value_ptr.instance.deinit();
            self.allocator.destroy(entry.value_ptr.instance);
            // Removing the current entry does not move the others, so the iteration stays valid.
            self.graph_instances.removeByPtr(entry.key_ptr);
        }
    }

    /// Atomically replaces a registered graph plan while retaining its stable handle and Animator binding.
    /// Compatible node state and runtime parameter overrides migrate. On allocation failure both instances and
    /// the registry remain unchanged. Success consumes `replacement` and releases the old instance.
    pub fn replaceGraphInstance(self: *AnimationService, handle: GraphHandle, replacement: *graph_instance_mod.GraphInstance) error{
        UnknownGraphHandle,
        GraphGenerationCapacityExceeded,
        OutOfMemory,
    }!void {
        const entry = self.graph_instances.getPtr(handle) orelse return error.UnknownGraphHandle;
        if (entry.generation == std.math.maxInt(u64)) return error.GraphGenerationCapacityExceeded;
        const fresh = try self.allocator.create(graph_instance_mod.GraphInstance);
        errdefer self.allocator.destroy(fresh);
        fresh.* = replacement.*;
        fresh.migrateCompatibleFrom(entry.instance);

        const old = entry.instance;
        entry.instance = fresh;
        entry.generation += 1;
        replacement.* = undefined;
        _ = old.deinit();
        self.allocator.destroy(old);
    }

    /// Returns the accumulated evaluation time of a registered graph, or null for an unknown handle.
    /// Returns the accumulated evaluation time of a registered graph, or null for an unknown handle.
    pub fn graphTime(self: *const AnimationService, handle: GraphHandle) ?f64 {
        const entry = self.graph_instances.get(handle) orelse return null;
        return entry.instance.time_s;
    }

    /// Returns the generation for a registered graph handle, incremented by every successful hot replacement.
    pub fn graphGeneration(self: *const AnimationService, handle: GraphHandle) ?u64 {
        const entry = self.graph_instances.get(handle) orelse return null;
        return entry.generation;
    }

    /// Returns why `entity`'s Animator graph was skipped on its last advance, or `null` when the graph ran or the
    /// Animator has none. The Animator keeps its controller pose while its graph fails.
    pub fn graphFailure(self: *const AnimationService, entity: engine.EntityHandle) ?GraphFailure {
        const rt = self.getAnimatorRuntime(entity) orelse return null;
        return rt.graph_failure;
    }

    /// Records a graph failure and logs it once per Animator, handle and graph generation.
    fn recordGraphFailure(
        self: *const AnimationService,
        diagnostics: *engine.Diagnostics,
        rt: *AnimatorRuntime,
        entity: engine.EntityHandle,
        failure: GraphFailure,
    ) void {
        rt.graph_failure = failure;
        const generation = self.graphGeneration(failure.handle) orelse 0;
        if (rt.logged_graph_failure) |logged| {
            if (logged.handle == failure.handle and logged.generation == generation) return;
        }
        rt.logged_graph_failure = .{ .handle = failure.handle, .generation = generation };
        var buffer: [192]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "graph {d} of Animator {d}:{d} skipped, controller pose kept: {s}", .{
            failure.handle, entity.index, entity.generation, @errorName(failure.err),
        }) catch "Animator graph skipped, controller pose kept";
        diagnostics.log(.warn, "animation", message) catch {};
    }

    /// Binds a graph instance to its first Animator and returns its mutable runtime.
    fn graphForAnimator(self: *AnimationService, handle: GraphHandle, entity: engine.EntityHandle) error{
        UnknownGraphHandle,
        GraphHandleAlreadyBound,
    }!*graph_instance_mod.GraphInstance {
        const entry = self.graph_instances.getPtr(handle) orelse return error.UnknownGraphHandle;
        const key: u64 = @bitCast(entity);
        if (entry.owner_entity) |owner_entity| {
            if (owner_entity != key) return error.GraphHandleAlreadyBound;
        } else {
            entry.owner_entity = key;
        }
        return entry.instance;
    }

    /// Transfers ownership of `clip` into the registry with ref_count = 1 and returns its `clip_id`.
    pub fn registerClip(self: *AnimationService, clip: clip_mod.AnimationClip) !u64 {
        const id = self.next_clip_id;
        self.next_clip_id += 1;
        try self.clips.put(self.allocator, id, .{ .clip = clip, .ref_count = 1 });
        return id;
    }

    /// Returns a borrowed pointer to the registered clip for `clip_id`, or `null` if not found.
    pub fn getClip(self: *const AnimationService, clip_id: u64) ?*const clip_mod.AnimationClip {
        if (self.clips.getPtr(clip_id)) |e| return &e.clip;
        return null;
    }

    /// Borrowed metadata for a clip supplied by the model importer. The name lives as long as the clip.
    pub const ClipInfo = struct { id: u64, name: ?[]const u8, duration_s: f32 };

    /// Inspect one entry of the imported model's clip ID slice.
    pub fn clipInfo(self: *const AnimationService, id: u64) ?ClipInfo {
        const clip = self.getClip(id) orelse return null;
        return .{ .id = id, .name = clip.name, .duration_s = clip.duration_s };
    }

    /// Resolve a game-defined role within one model. Earlier aliases take precedence.
    pub fn resolveModelClip(self: *const AnimationService, ids: []const u64, aliases: []const []const u8) ?u64 {
        for (aliases) |alias| {
            for (ids) |id| {
                const clip = self.clipInfo(id) orelse continue;
                if (clip.name) |name| {
                    if (std.ascii.eqlIgnoreCase(alias, name)) return id;
                }
            }
        }
        return null;
    }

    /// Finds a registered clip ID by its `AnimationClip.name` (or URI).
    /// Returns `null` if no registered clip matches `name`.
    pub fn findClipByName(self: *const AnimationService, name: []const u8) ?u64 {
        var it = self.clips.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.clip.name) |clip_name| {
                if (std.mem.eql(u8, clip_name, name)) return entry.key_ptr.*;
            }
        }
        return null;
    }

    /// Adds a named gameplay event to a registered clip.
    pub fn addClipEvent(self: *AnimationService, clip_id: u64, event: clip_mod.ClipEvent) !void {
        const entry = self.clips.getPtr(clip_id) orelse return error.InvalidClip;
        try entry.clip.addEvent(event);
    }

    /// Increments the reference count for `clip_id`. Returns false if not found.
    pub fn retainClip(self: *AnimationService, clip_id: u64) bool {
        if (self.clips.getPtr(clip_id)) |e| {
            e.ref_count += 1;
            return true;
        }
        return false;
    }

    /// Decrements the reference count for `clip_id`, destroying the clip when it reaches 0.
    pub fn releaseClip(self: *AnimationService, clip_id: u64) bool {
        if (self.clips.getPtr(clip_id)) |e| {
            if (e.ref_count > 1) {
                e.ref_count -= 1;
                return false;
            }
        } else {
            return false;
        }
        return self.destroyClipEntry(clip_id);
    }

    /// Removes `clip_id` if no other owner (e.g. a controller) holds a reference; returns `error.ClipInUse` if `ref_count > 1`.
    pub fn removeClip(self: *AnimationService, clip_id: u64) error{ClipInUse}!bool {
        if (self.clips.getPtr(clip_id)) |e| {
            if (e.ref_count > 1) return error.ClipInUse;
        } else {
            return false;
        }
        return self.destroyClipEntry(clip_id);
    }

    fn destroyClipEntry(self: *AnimationService, clip_id: u64) bool {
        if (self.clips.fetchRemove(clip_id)) |kv| {
            var c = kv.value.clip;
            c.deinit();
            return true;
        }
        return false;
    }

    /// Validates and deep-clones `asset` into an owned arena with `ref_count = 1`, retaining all
    /// referenced clips, and returns its `controller_id`.
    pub fn registerController(self: *AnimationService, asset: assets_mod.AnimationControllerAsset) !u64 {
        try asset.validate();

        // Validate that all referenced clip IDs exist in `self.clips` before allocating or retaining.
        var clip_ref_count: usize = 0;
        for (asset.state_machines) |sm| {
            for (sm.states) |st| {
                if (st.kind == .clip) {
                    if (!self.clips.contains(st.kind.clip)) return error.InvalidClipReference;
                    clip_ref_count += 1;
                }
            }
        }
        for (asset.blend_spaces_1d) |bs| {
            for (bs.samples) |s| {
                if (!self.clips.contains(s.clip_id)) return error.InvalidClipReference;
                clip_ref_count += 1;
            }
        }
        for (asset.blend_spaces_2d) |bs| {
            for (bs.samples) |s| {
                if (!self.clips.contains(s.clip_id)) return error.InvalidClipReference;
                clip_ref_count += 1;
            }
        }

        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        const a = arena.allocator();
        const cloned_name = try a.dupe(u8, asset.name);
        const cloned_params = try a.alloc(parameters_mod.ParameterDef, asset.parameters.len);
        for (asset.parameters, 0..) |p, i| {
            cloned_params[i] = .{
                .id = p.id,
                .name = try a.dupe(u8, p.name),
                .default_value = p.default_value,
            };
        }

        const cloned_sms = try a.alloc(state_machine_mod.AnimationStateMachine, asset.state_machines.len);
        for (asset.state_machines, 0..) |sm, i| {
            const states = try a.alloc(state_machine_mod.AnimationState, sm.states.len);
            for (sm.states, 0..) |st, si| {
                states[si] = .{
                    .id = st.id,
                    .name = try a.dupe(u8, st.name),
                    .kind = st.kind,
                    .looping = st.looping,
                    .speed = st.speed,
                };
            }
            const transitions = try a.alloc(state_machine_mod.StateTransition, sm.transitions.len);
            for (sm.transitions, 0..) |tr, ti| {
                transitions[ti] = .{
                    .from_state = tr.from_state,
                    .to_state = tr.to_state,
                    .any_state = tr.any_state,
                    .priority = tr.priority,
                    .exit_time = tr.exit_time,
                    .duration_s = tr.duration_s,
                    .can_interrupt = tr.can_interrupt,
                    .mode = tr.mode,
                    .condition_mode = tr.condition_mode,
                    .conditions = try a.dupe(state_machine_mod.TransitionCondition, tr.conditions),
                };
            }
            cloned_sms[i] = .{
                .states = states,
                .transitions = transitions,
                .initial_state_id = sm.initial_state_id,
            };
        }

        const cloned_bs1 = try a.alloc(blend_space_mod.BlendSpace1D, asset.blend_spaces_1d.len);
        for (asset.blend_spaces_1d, 0..) |bs, i| {
            cloned_bs1[i] = .{
                .id = bs.id,
                .name = try a.dupe(u8, bs.name),
                .param_x_id = bs.param_x_id,
                .samples = try a.dupe(blend_space_mod.Sample1D, bs.samples),
            };
        }

        const cloned_bs2 = try a.alloc(blend_space_mod.BlendSpace2D, asset.blend_spaces_2d.len);
        for (asset.blend_spaces_2d, 0..) |bs, i| {
            cloned_bs2[i] = .{
                .id = bs.id,
                .name = try a.dupe(u8, bs.name),
                .param_x_id = bs.param_x_id,
                .param_y_id = bs.param_y_id,
                .samples = try a.dupe(blend_space_mod.Sample2D, bs.samples),
            };
        }

        // Pre-reserve both retained_list and controllers map before mutating any clip ref_count.
        var retained_list: std.ArrayList(u64) = .empty;
        try retained_list.ensureUnusedCapacity(a, clip_ref_count);
        try self.controllers.ensureUnusedCapacity(self.allocator, 1);

        for (cloned_sms) |sm| {
            for (sm.states) |st| {
                if (st.kind == .clip) {
                    const cid = st.kind.clip;
                    if (self.retainClip(cid)) retained_list.appendAssumeCapacity(cid);
                }
            }
        }
        for (cloned_bs1) |bs| {
            for (bs.samples) |s| {
                if (self.retainClip(s.clip_id)) retained_list.appendAssumeCapacity(s.clip_id);
            }
        }
        for (cloned_bs2) |bs| {
            for (bs.samples) |s| {
                if (self.retainClip(s.clip_id)) retained_list.appendAssumeCapacity(s.clip_id);
            }
        }

        const id = self.next_controller_id;
        self.next_controller_id += 1;
        self.controllers.putAssumeCapacity(id, .{
            .arena = arena,
            .asset = .{
                .name = cloned_name,
                .version = asset.version,
                .parameters = cloned_params,
                .state_machines = cloned_sms,
                .blend_spaces_1d = cloned_bs1,
                .blend_spaces_2d = cloned_bs2,
            },
            .retained_clips = retained_list.items,
            .ref_count = 1,
        });
        return id;
    }

    /// Returns the registered `AnimationControllerAsset` for `id`, or `null` if not found.
    pub fn getController(self: *const AnimationService, id: u64) ?*const assets_mod.AnimationControllerAsset {
        if (self.controllers.getPtr(id)) |ce| return &ce.asset;
        return null;
    }

    /// Increments the reference count for `id`. Returns `false` if not found.
    pub fn retainController(self: *AnimationService, id: u64) bool {
        if (self.controllers.getPtr(id)) |ce| {
            ce.ref_count += 1;
            return true;
        }
        return false;
    }

    /// Decrements the reference count for `id`, destroying the controller and releasing its retained clips when it reaches `0`.
    pub fn releaseController(self: *AnimationService, id: u64) bool {
        if (self.controllers.getPtr(id)) |ce| {
            if (ce.ref_count > 1) {
                ce.ref_count -= 1;
                return false;
            }
        } else {
            return false;
        }
        if (self.controllers.fetchRemove(id)) |kv| {
            for (kv.value.retained_clips) |cid| _ = self.releaseClip(cid);
            kv.value.arena.deinit();
            self.allocator.destroy(kv.value.arena);
            return true;
        }
        return false;
    }

    /// Releases one reference to `id` (respecting `ref_count`).
    pub fn removeController(self: *AnimationService, id: u64) bool {
        return self.releaseController(id);
    }

    /// Returns the `AnimatorRuntime` for `entity`, creating and initializing one if absent.
    pub fn getOrCreateAnimatorRuntime(self: *AnimationService, entity: engine.EntityHandle) !*AnimatorRuntime {
        const key: u64 = @bitCast(entity);
        const gop = try self.animator_runtimes.getOrPut(self.allocator, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = AnimatorRuntime.init(self.allocator);
        }
        return gop.value_ptr;
    }

    /// Returns a read-only pointer to `entity`'s `AnimatorRuntime`, or `null` if none exists.
    pub fn getAnimatorRuntime(self: *const AnimationService, entity: engine.EntityHandle) ?*const AnimatorRuntime {
        const key: u64 = @bitCast(entity);
        return self.animator_runtimes.getPtr(key);
    }

    /// Returns a mutable `AnimatorRuntime` for `entity`, or `null` when it has not been advanced yet.
    /// The runtime is owned by the service and remains valid until the service removes that entity's runtime.
    pub fn getAnimatorRuntimeMut(self: *AnimationService, entity: engine.EntityHandle) ?*AnimatorRuntime {
        const key: u64 = @bitCast(entity);
        return self.animator_runtimes.getPtr(key);
    }

    /// Returns `true` if `entity` currently holds a snapshotted interrupted pose for `layer_idx`.
    pub fn hasInterruptedPose(self: *const AnimationService, entity: engine.EntityHandle, layer_idx: usize) bool {
        if (layer_idx >= assets_mod.Animator.MAX_LAYERS) return false;
        const rt = self.getAnimatorRuntime(entity) orelse return false;
        return rt.has_interrupted_pose[layer_idx];
    }

    /// Returns a read-only pointer to `entity`'s evaluated `PoseBuffer`, or `null` if no runtime exists.
    pub fn getAnimatorPose(self: *const AnimationService, entity: engine.EntityHandle) ?*const pose_mod.PoseBuffer {
        const key: u64 = @bitCast(entity);
        if (self.animator_runtimes.getPtr(key)) |rt| return &rt.pose_buffer;
        return null;
    }

    /// Destroys `entity`'s `AnimatorRuntime` and scratch gather buffer, releasing any retained controller reference.
    pub fn removeAnimatorRuntime(self: *AnimationService, entity: engine.EntityHandle) void {
        const key: u64 = @bitCast(entity);
        if (self.animator_runtimes.fetchRemove(key)) |kv| {
            var rt = kv.value;
            if (rt.initialized_controller_id != 0) {
                _ = self.releaseController(rt.initialized_controller_id);
            }
            rt.deinit(self.allocator);
        }
        if (self.scratch_gather.fetchRemove(key)) |skv| {
            var list = skv.value;
            list.deinit(self.allocator);
        }
    }
};

fn jsonAsU32(val: std.json.Value) !u32 {
    return switch (val) {
        .integer => |i| if (i >= 0 and i <= std.math.maxInt(u32)) @intCast(i) else error.InvalidAnimCtrlJson,
        else => error.InvalidAnimCtrlJson,
    };
}

fn jsonAsI32(val: std.json.Value) !i32 {
    return switch (val) {
        .integer => |i| if (i >= std.math.minInt(i32) and i <= std.math.maxInt(i32)) @intCast(i) else error.InvalidAnimCtrlJson,
        else => error.InvalidAnimCtrlJson,
    };
}

fn jsonAsU64(val: std.json.Value) !u64 {
    return switch (val) {
        .integer => |i| if (i >= 0) @intCast(i) else error.InvalidAnimCtrlJson,
        else => error.InvalidAnimCtrlJson,
    };
}

fn jsonAsF32(val: std.json.Value) !f32 {
    return switch (val) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => error.InvalidAnimCtrlJson,
    };
}

fn jsonAsBool(val: std.json.Value) !bool {
    return switch (val) {
        .bool => |b| b,
        else => error.InvalidAnimCtrlJson,
    };
}

fn jsonAsString(val: std.json.Value) ![]const u8 {
    return switch (val) {
        .string => |s| s,
        else => error.InvalidAnimCtrlJson,
    };
}

fn parseConditionMode(s: []const u8) !state_machine_mod.ConditionMode {
    if (std.mem.eql(u8, s, "all")) return .all;
    if (std.mem.eql(u8, s, "any")) return .any;
    return error.InvalidAnimCtrlJson;
}

fn parseConditionOp(s: []const u8) !state_machine_mod.ConditionOp {
    if (std.mem.eql(u8, s, "eq")) return .eq;
    if (std.mem.eql(u8, s, "neq")) return .neq;
    if (std.mem.eql(u8, s, "gt")) return .gt;
    if (std.mem.eql(u8, s, "gte")) return .gte;
    if (std.mem.eql(u8, s, "lt")) return .lt;
    if (std.mem.eql(u8, s, "lte")) return .lte;
    if (std.mem.eql(u8, s, "is_true")) return .is_true;
    if (std.mem.eql(u8, s, "is_false")) return .is_false;
    if (std.mem.eql(u8, s, "triggered")) return .triggered;
    return error.InvalidAnimCtrlJson;
}

/// Clip named by an `.animctrl` document, waiting for its registered ID. `target` points into the parsed asset.
const PendingClipRef = struct {
    name: []const u8,
    target: *u64,
};

/// Placeholder of a clip ID that is still a `PendingClipRef`. JSON integers never reach this value.
const UNRESOLVED_CLIP_ID: u64 = std.math.maxInt(u64);

/// Parsed `.animctrl` document. All memory belongs to the allocator passed to `parseAnimCtrlJson`.
const ParsedController = struct {
    asset: assets_mod.AnimationControllerAsset,
    pending_clips: []const PendingClipRef,
};

/// Stores the integer clip ID of `obj` in `target`, or records its clip name in `pending`.
fn readClipRef(
    alloc: std.mem.Allocator,
    pending: *std.ArrayList(PendingClipRef),
    obj: std.json.ObjectMap,
    target: *u64,
) !void {
    const value = obj.get("clip_id") orelse obj.get("clip_uri") orelse return error.InvalidAnimCtrlJson;
    if (value == .integer and obj.get("clip_id") != null) {
        target.* = try jsonAsU64(value);
        return;
    }
    target.* = UNRESOLVED_CLIP_ID;
    try pending.append(alloc, .{ .name = try jsonAsString(value), .target = target });
}

/// Replaces every pending clip name with the ID registered in `svc`. Owner thread only: it reads the clip table.
/// Errors: `InvalidAnimCtrlJson` when a name is not registered.
fn resolvePendingClips(svc: *const AnimationService, pending: []const PendingClipRef) error{InvalidAnimCtrlJson}!void {
    for (pending) |ref| ref.target.* = svc.findClipByName(ref.name) orelse return error.InvalidAnimCtrlJson;
}

/// Parses an `.animctrl` document without touching any service, so it may run on a worker thread. Clip names stay in
/// `pending_clips` until `resolvePendingClips` runs. Memory is not freed on error, so `alloc` must be an arena.
fn parseAnimCtrlJson(alloc: std.mem.Allocator, source: []const u8) !ParsedController {
    var pending: std.ArrayList(PendingClipRef) = .empty;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, source, .{});
    if (parsed.value != .object) return error.InvalidAnimCtrlJson;
    const root = parsed.value.object;

    const name = if (root.get("name")) |v| try jsonAsString(v) else return error.InvalidAnimCtrlJson;
    const version: u32 = if (root.get("version")) |v| try jsonAsU32(v) else 1;

    var params: []parameters_mod.ParameterDef = &.{};
    if (root.get("parameters")) |pv| {
        if (pv != .array) return error.InvalidAnimCtrlJson;
        params = try alloc.alloc(parameters_mod.ParameterDef, pv.array.items.len);
        for (pv.array.items, 0..) |item, i| {
            if (item != .object) return error.InvalidAnimCtrlJson;
            const obj = item.object;
            const pid = try jsonAsU32(obj.get("id") orelse return error.InvalidAnimCtrlJson);
            const pname = try jsonAsString(obj.get("name") orelse return error.InvalidAnimCtrlJson);
            const ptype_str = try jsonAsString(obj.get("type") orelse return error.InvalidAnimCtrlJson);
            const def_val_opt = obj.get("default");
            const default_value: parameters_mod.ParamValue = if (std.mem.eql(u8, ptype_str, "bool") or std.mem.eql(u8, ptype_str, "bool_"))
                .{ .bool_ = if (def_val_opt) |dv| try jsonAsBool(dv) else false }
            else if (std.mem.eql(u8, ptype_str, "float"))
                .{ .float = if (def_val_opt) |dv| try jsonAsF32(dv) else 0.0 }
            else if (std.mem.eql(u8, ptype_str, "int"))
                .{ .int = if (def_val_opt) |dv| try jsonAsI32(dv) else 0 }
            else if (std.mem.eql(u8, ptype_str, "trigger"))
                .{ .trigger = if (def_val_opt) |dv| try jsonAsBool(dv) else false }
            else
                return error.InvalidAnimCtrlJson;

            params[i] = .{
                .id = pid,
                .name = pname,
                .default_value = default_value,
            };
        }
    }

    var bs1_list: []blend_space_mod.BlendSpace1D = &.{};
    if (root.get("blend_spaces_1d")) |bv| {
        if (bv != .array) return error.InvalidAnimCtrlJson;
        bs1_list = try alloc.alloc(blend_space_mod.BlendSpace1D, bv.array.items.len);
        for (bv.array.items, 0..) |item, i| {
            if (item != .object) return error.InvalidAnimCtrlJson;
            const obj = item.object;
            const id = try jsonAsU32(obj.get("id") orelse return error.InvalidAnimCtrlJson);
            const bname = if (obj.get("name")) |nv| try jsonAsString(nv) else "";
            const px = if (obj.get("param_x_id")) |pxv| try jsonAsU32(pxv) else 0;
            var samples: []blend_space_mod.Sample1D = &.{};
            if (obj.get("samples")) |sv| {
                if (sv != .array) return error.InvalidAnimCtrlJson;
                samples = try alloc.alloc(blend_space_mod.Sample1D, sv.array.items.len);
                for (sv.array.items, 0..) |sitem, si| {
                    if (sitem != .object) return error.InvalidAnimCtrlJson;
                    const sobj = sitem.object;
                    samples[si] = .{
                        .position = try jsonAsF32(sobj.get("position") orelse return error.InvalidAnimCtrlJson),
                        .clip_id = 0,
                    };
                    try readClipRef(alloc, &pending, sobj, &samples[si].clip_id);
                }
            }
            bs1_list[i] = .{ .id = id, .name = bname, .param_x_id = px, .samples = samples };
        }
    }

    var bs2_list: []blend_space_mod.BlendSpace2D = &.{};
    if (root.get("blend_spaces_2d")) |bv| {
        if (bv != .array) return error.InvalidAnimCtrlJson;
        bs2_list = try alloc.alloc(blend_space_mod.BlendSpace2D, bv.array.items.len);
        for (bv.array.items, 0..) |item, i| {
            if (item != .object) return error.InvalidAnimCtrlJson;
            const obj = item.object;
            const id = try jsonAsU32(obj.get("id") orelse return error.InvalidAnimCtrlJson);
            const bname = if (obj.get("name")) |nv| try jsonAsString(nv) else "";
            const px = if (obj.get("param_x_id")) |pxv| try jsonAsU32(pxv) else 0;
            const py = if (obj.get("param_y_id")) |pyv| try jsonAsU32(pyv) else 0;
            var samples: []blend_space_mod.Sample2D = &.{};
            if (obj.get("samples")) |sv| {
                if (sv != .array) return error.InvalidAnimCtrlJson;
                samples = try alloc.alloc(blend_space_mod.Sample2D, sv.array.items.len);
                for (sv.array.items, 0..) |sitem, si| {
                    if (sitem != .object) return error.InvalidAnimCtrlJson;
                    const sobj = sitem.object;
                    samples[si] = .{
                        .x = try jsonAsF32(sobj.get("x") orelse return error.InvalidAnimCtrlJson),
                        .y = try jsonAsF32(sobj.get("y") orelse return error.InvalidAnimCtrlJson),
                        .clip_id = 0,
                    };
                    try readClipRef(alloc, &pending, sobj, &samples[si].clip_id);
                }
            }
            bs2_list[i] = .{ .id = id, .name = bname, .param_x_id = px, .param_y_id = py, .samples = samples };
        }
    }

    var sm_list: []state_machine_mod.AnimationStateMachine = &.{};
    if (root.get("state_machines")) |smv| {
        if (smv != .array) return error.InvalidAnimCtrlJson;
        sm_list = try alloc.alloc(state_machine_mod.AnimationStateMachine, smv.array.items.len);
        for (smv.array.items, 0..) |item, i| {
            if (item != .object) return error.InvalidAnimCtrlJson;
            const obj = item.object;
            const initial_id = try jsonAsU32(obj.get("initial_state_id") orelse return error.InvalidAnimCtrlJson);

            var states: []state_machine_mod.AnimationState = &.{};
            if (obj.get("states")) |stv| {
                if (stv != .array) return error.InvalidAnimCtrlJson;
                states = try alloc.alloc(state_machine_mod.AnimationState, stv.array.items.len);
                for (stv.array.items, 0..) |sitem, si| {
                    if (sitem != .object) return error.InvalidAnimCtrlJson;
                    const sobj = sitem.object;
                    const sid = try jsonAsU32(sobj.get("id") orelse return error.InvalidAnimCtrlJson);
                    const sname = try jsonAsString(sobj.get("name") orelse return error.InvalidAnimCtrlJson);
                    const looping = if (sobj.get("looping")) |lv| try jsonAsBool(lv) else true;
                    const speed = if (sobj.get("speed")) |spv| try jsonAsF32(spv) else 1.0;

                    const kind: state_machine_mod.StateKind = if (sobj.get("clip_id") != null or sobj.get("clip_uri") != null)
                        .{ .clip = 0 }
                    else if (sobj.get("blend_space_1d")) |bsv|
                        .{ .blend_space_1d = try jsonAsU32(bsv) }
                    else if (sobj.get("blend_space_2d")) |bsv2|
                        .{ .blend_space_2d = try jsonAsU32(bsv2) }
                    else
                        return error.InvalidAnimCtrlJson;

                    states[si] = .{
                        .id = sid,
                        .name = sname,
                        .kind = kind,
                        .looping = looping,
                        .speed = speed,
                    };
                    if (kind == .clip) try readClipRef(alloc, &pending, sobj, &states[si].kind.clip);
                }
            }

            var transitions: []state_machine_mod.StateTransition = &.{};
            if (obj.get("transitions")) |trv| {
                if (trv != .array) return error.InvalidAnimCtrlJson;
                transitions = try alloc.alloc(state_machine_mod.StateTransition, trv.array.items.len);
                for (trv.array.items, 0..) |titem, ti| {
                    if (titem != .object) return error.InvalidAnimCtrlJson;
                    const tobj = titem.object;
                    const from_state = if (tobj.get("from_state")) |fv| try jsonAsU32(fv) else 0;
                    const to_state = try jsonAsU32(tobj.get("to_state") orelse return error.InvalidAnimCtrlJson);
                    const any_state = if (tobj.get("any_state")) |av| try jsonAsBool(av) else false;
                    const priority = if (tobj.get("priority")) |prv| try jsonAsI32(prv) else 0;
                    const exit_time: ?f32 = if (tobj.get("exit_time")) |etv| (if (etv == .null) null else try jsonAsF32(etv)) else null;
                    const duration_s = if (tobj.get("duration_s")) |dv| try jsonAsF32(dv) else 0.0;
                    const can_interrupt = if (tobj.get("can_interrupt")) |civ| try jsonAsBool(civ) else true;
                    const condition_mode: state_machine_mod.ConditionMode = if (tobj.get("condition_mode")) |cmv|
                        try parseConditionMode(try jsonAsString(cmv))
                    else
                        .all;
                    const mode: state_machine_mod.TransitionMode = if (tobj.get("mode")) |mv| blk: {
                        const ms = try jsonAsString(mv);
                        if (std.mem.eql(u8, ms, "crossfade")) break :blk .crossfade;
                        if (std.mem.eql(u8, ms, "frozen_pose")) break :blk .frozen_pose;
                        return error.InvalidAnimCtrlJson;
                    } else .crossfade;

                    var conds: []state_machine_mod.TransitionCondition = &.{};
                    if (tobj.get("conditions")) |cv| {
                        if (cv != .array) return error.InvalidAnimCtrlJson;
                        conds = try alloc.alloc(state_machine_mod.TransitionCondition, cv.array.items.len);
                        for (cv.array.items, 0..) |citem, ci| {
                            if (citem != .object) return error.InvalidAnimCtrlJson;
                            const cobj = citem.object;
                            const param_id = try jsonAsU32(cobj.get("param_id") orelse return error.InvalidAnimCtrlJson);
                            const op = try parseConditionOp(try jsonAsString(cobj.get("op") orelse return error.InvalidAnimCtrlJson));
                            var threshold: parameters_mod.ParamValue = .{ .bool_ = false };
                            if (cobj.get("threshold")) |tv| {
                                // Match parameter type if known so integer JSON literals coerce cleanly to float.
                                var param_type: ?parameters_mod.ParamType = null;
                                for (params) |p| {
                                    if (p.id == param_id) {
                                        param_type = p.default_value.paramType();
                                        break;
                                    }
                                }
                                threshold = switch (tv) {
                                    .bool => |b| .{ .bool_ = b },
                                    .float => |f| .{ .float = @floatCast(f) },
                                    .integer => |iv| if (param_type == .float)
                                        .{ .float = @floatFromInt(iv) }
                                    else if (iv >= std.math.minInt(i32) and iv <= std.math.maxInt(i32))
                                        .{ .int = @intCast(iv) }
                                    else
                                        return error.InvalidAnimCtrlJson,
                                    else => return error.InvalidAnimCtrlJson,
                                };
                            }
                            conds[ci] = .{
                                .param_id = param_id,
                                .op = op,
                                .threshold = threshold,
                            };
                        }
                    }

                    transitions[ti] = .{
                        .from_state = from_state,
                        .to_state = to_state,
                        .any_state = any_state,
                        .priority = priority,
                        .exit_time = exit_time,
                        .duration_s = duration_s,
                        .can_interrupt = can_interrupt,
                        .mode = mode,
                        .condition_mode = condition_mode,
                        .conditions = conds,
                    };
                }
            }

            sm_list[i] = .{
                .states = states,
                .transitions = transitions,
                .initial_state_id = initial_id,
            };
        }
    }

    return .{
        .asset = .{
            .name = name,
            .version = version,
            .parameters = params,
            .state_machines = sm_list,
            .blend_spaces_1d = bs1_list,
            .blend_spaces_2d = bs2_list,
        },
        .pending_clips = pending.items,
    };
}

/// Self-contained `.animctrl` asset payload staged on worker threads. Its clip names are resolved and the controller is
/// registered with `AnimationService` on the host thread during `AssetService` commit, so a clip only has to be
/// registered by then.
pub const LoadedControllerAsset = struct {
    arena: std.heap.ArenaAllocator,
    asset: assets_mod.AnimationControllerAsset,
    anim_svc: *AnimationService,
    /// Clip names still to be resolved. Empty after a successful commit.
    pending_clips: []const PendingClipRef = &.{},
    controller_id: u64 = 0,
    registered: bool = false,

    /// Releases the controller reference in `AnimationService` (if registered) and frees the staged asset arena.
    pub fn deinit(self: *LoadedControllerAsset) void {
        if (self.registered) {
            _ = self.anim_svc.releaseController(self.controller_id);
            self.registered = false;
        }
        self.arena.deinit();
    }
};

/// Registers asset loaders for `.animctrl` controllers and `.zanim` graph assets with `AssetsMod.AssetService`
/// without introducing a compile-time dependency from `animation` on `assets`.
///
/// The loaders may run on worker threads: they only parse. Clip names, node types and declared pins are checked against
/// `anim_svc` when the asset commits on the owner thread. An unknown name fails that commit, so the error comes from
/// `loadUri`, `AssetRequest.complete` or the reload call, and no controller or asset version is published.
pub fn registerWithAssetService(
    comptime AssetsMod: type,
    asset_svc: *AssetsMod.AssetService,
    anim_svc: *AnimationService,
    owner_id: u64,
) !void {
    const Helper = struct {
        const vtable: AssetsMod.AssetLoaderVTable = .{
            .load = loadFn,
        };
        const graph_vtable: AssetsMod.AssetLoaderVTable = .{
            .load = loadGraphFn,
        };

        fn loadFn(load_ctx: *AssetsMod.AssetLoadContext, source: []const u8) anyerror!void {
            const svc: *AnimationService = @ptrCast(@alignCast(load_ctx.loader_context orelse return error.MissingLoaderContext));
            var arena = std.heap.ArenaAllocator.init(load_ctx.allocator);
            errdefer arena.deinit();

            const parsed = try parseAnimCtrlJson(arena.allocator(), source);
            try parsed.asset.validate();

            try load_ctx.setPrimaryTyped(LoadedControllerAsset, "animation.controller", .{
                .arena = arena,
                .asset = parsed.asset,
                .anim_svc = svc,
                .pending_clips = parsed.pending_clips,
            });
            load_ctx.setOnCommitRemap(onCommitRemapFn, svc);
        }

        fn loadGraphFn(load_ctx: *AssetsMod.AssetLoadContext, source: []const u8) anyerror!void {
            const svc: *AnimationService = @ptrCast(@alignCast(load_ctx.loader_context orelse return error.MissingLoaderContext));
            var parsed = try graph_format.parse(load_ctx.allocator, source, null);
            var transferred = false;
            errdefer if (!transferred) parsed.deinit();
            try load_ctx.setPrimaryTyped(graph_asset_mod.AnimationGraphAsset, "animation.graph", parsed);
            transferred = true;
            load_ctx.setOnCommitRemap(onCommitGraphFn, svc);
        }

        fn onCommitGraphFn(
            user_data: ?*anyopaque,
            primary_typed_value: ?*anyopaque,
            _: AssetsMod.loader.HandleRemapTable,
        ) anyerror!void {
            const svc: *AnimationService = @ptrCast(@alignCast(user_data orelse return error.MissingAnimationService));
            const asset: *graph_asset_mod.AnimationGraphAsset = @ptrCast(@alignCast(primary_typed_value orelse return error.MissingGraphPayload));
            try graph_format.validate(svc.allocator, &svc.graph_nodes, asset);
        }

        fn onCommitRemapFn(
            user_data: ?*anyopaque,
            primary_typed_value: ?*anyopaque,
            _: AssetsMod.loader.HandleRemapTable,
        ) anyerror!void {
            const svc: *AnimationService = @ptrCast(@alignCast(user_data orelse return error.MissingAnimationService));
            const payload: *LoadedControllerAsset = @ptrCast(@alignCast(primary_typed_value orelse return error.MissingControllerPayload));
            try resolvePendingClips(svc, payload.pending_clips);
            payload.pending_clips = &.{};
            const ctrl_id = try svc.registerController(payload.asset);
            payload.controller_id = ctrl_id;
            payload.registered = true;
        }
    };
    try asset_svc.registerLoader(.{
        .id = "official.animation.controller",
        .extension = ".animctrl",
        .priority = 100,
        .owner_id = owner_id,
        .vtable = &Helper.vtable,
        .context = anim_svc,
    });
    errdefer _ = asset_svc.unregisterLoadersByOwner(owner_id);
    try asset_svc.registerLoader(.{
        .id = "official.animation.graph",
        .extension = ".zanim",
        .priority = 100,
        .owner_id = owner_id,
        .vtable = &Helper.graph_vtable,
        .context = anim_svc,
    });
}

/// Registers the built-in node types used by `.zanim` assets. Call once during module setup,
/// before loading graph assets or registering external node types.
pub fn registerBuiltinGraphNodes(anim_svc: *AnimationService) graph_node_registry.RegisterError!void {
    try graph_builtins.registerBuiltins(&anim_svc.graph_nodes);
}

/// Registers a custom animation graph node owned by the plugin currently building or starting
/// in `app`, looking up `AnimationService` from `app.resources`.
///
/// The node's `NodeLifetime` is automatically revoked when that plugin rolls back or stops,
/// without invoking provider callbacks.
/// Errors: `AnimationServiceUnavailable`, `NotBuildingPlugin`, `PluginRegistrationClosed`,
/// and every `graph_node_registry.RegisterError`.
pub fn registerPluginGraphNode(app: *engine.App, descriptor: graph_node_registry.NodeDescriptor) !u32 {
    const service = app.resources.get(AnimationService) orelse return error.AnimationServiceUnavailable;
    return service.registerPluginGraphNode(app, descriptor);
}

fn advanceClock(ctx: *engine.SystemContext, clock: player_mod.AnimationClock, dt: f32) !void {
    const svc = ctx.resources.get(AnimationService) orelse return;
    if (!std.math.isFinite(dt) or dt <= 0.0) return;

    var q = try ctx.query(.{
        .write = .{player_mod.AnimationPlayer},
        .optional = .{player_mod.AnimationTransitions},
    });
    defer q.deinit();
    while (q.next()) |row| {
        const player = row.write(player_mod.AnimationPlayer);
        if (player.clock != clock) continue;
        if (ctx.world.get(row.entity, player_mod.AnimationTransitions)) |trans| {
            trans.update(player, dt);
        }

        for (player.active[0..player.active_count]) |*act| {
            if (!std.math.isFinite(act.weight)) act.weight = 0.0;
            if (!std.math.isFinite(act.seek_time)) act.seek_time = 0.0;
            if (act.paused or act.completed or !std.math.isFinite(act.speed) or act.speed == 0.0) continue;
            const c = svc.getClip(act.clip_id) orelse continue;
            if (!std.math.isFinite(c.duration_s) or c.duration_s <= 0.0) {
                if (act.mode == .once) act.completed = true;
                continue;
            }
            // A reverse one-shot that was just started (`last_seek_time == null`) at `0.0` is already at its
            // end; play it from the clip end instead so it runs backwards once and completes at `0.0`.
            const fresh_reverse_once = act.mode == .once and act.speed < 0.0 and
                act.last_seek_time == null and act.seek_time == 0.0;
            const prev_t = if (fresh_reverse_once) c.duration_s else std.math.clamp(act.seek_time, 0.0, c.duration_s);
            const advanced_before = act.last_seek_time != null;
            act.last_seek_time = prev_t;
            var next_t = prev_t + dt * act.speed;
            if (!std.math.isFinite(next_t)) continue;

            switch (act.mode) {
                .once => {
                    if (next_t >= c.duration_s) {
                        next_t = c.duration_s;
                        act.completed = true;
                    } else if (act.speed < 0.0 and next_t <= 0.0) {
                        // Reaching the start in reverse completes, mirroring `>= duration` going forward.
                        next_t = 0.0;
                        act.completed = true;
                    }
                    try emitCrossedEvents(ctx, row.entity, act.clip_id, c, prev_t, next_t, act.weight);
                },
                .looping => {
                    if (act.speed > 0.0 and next_t >= c.duration_s) {
                        try emitCrossedEvents(ctx, row.entity, act.clip_id, c, prev_t, c.duration_s, act.weight);
                        const total_loops_f = @floor(next_t / c.duration_s);
                        const full_loops: usize = if (std.math.isFinite(total_loops_f) and total_loops_f > 1.0)
                            @intFromFloat(@min(@max(total_loops_f - 1.0, 0.0), 16.0))
                        else
                            0;
                        if (c.events.items.len > 0) {
                            for (0..full_loops) |_| {
                                try emitCrossedEvents(ctx, row.entity, act.clip_id, c, 0.0, c.duration_s, act.weight);
                            }
                        }
                        next_t = @mod(next_t, c.duration_s);
                        // Landing exactly on the loop start leaves the t=0 events to the next advance, whose
                        // segment starts at 0 and includes them; emitting them here as well fires them twice.
                        if (next_t > 0.0) {
                            try emitCrossedEvents(ctx, row.entity, act.clip_id, c, 0.0, next_t, act.weight);
                        }
                    } else if (act.speed < 0.0 and next_t < 0.0) {
                        // A previous reverse step that landed exactly on 0 already emitted the t=0 events (its
                        // segment ends at 0 and includes them); the empty segment from 0 would fire them again.
                        if (!(advanced_before and prev_t == 0.0)) {
                            try emitCrossedEvents(ctx, row.entity, act.clip_id, c, prev_t, 0.0, act.weight);
                        }
                        const full_loops_f = @floor((-next_t) / c.duration_s);
                        const full_loops: usize = if (std.math.isFinite(full_loops_f))
                            @intFromFloat(@min(@max(full_loops_f, 0.0), 16.0))
                        else
                            0;
                        if (c.events.items.len > 0) {
                            for (0..full_loops) |_| {
                                try emitCrossedEvents(ctx, row.entity, act.clip_id, c, c.duration_s, 0.0, act.weight);
                            }
                        }
                        next_t = @mod(next_t, c.duration_s);
                        if (next_t < 0.0) next_t += c.duration_s;
                        if (next_t > 0.0) {
                            try emitCrossedEvents(ctx, row.entity, act.clip_id, c, c.duration_s, next_t, act.weight);
                        }
                    } else {
                        try emitCrossedEvents(ctx, row.entity, act.clip_id, c, prev_t, next_t, act.weight);
                    }
                },
            }
            act.seek_time = next_t;
        }
    }
}

fn emitCrossedEvents(
    ctx: *engine.SystemContext,
    player_entity: engine.EntityHandle,
    clip_id: u64,
    c: *const clip_mod.AnimationClip,
    t0: f32,
    t1: f32,
    weight: f32,
) !void {
    const lo = @min(t0, t1);
    const hi = @max(t0, t1);
    const forward = t1 >= t0;
    const len = c.events.items.len;
    for (0..len) |idx| {
        const ev = c.events.items[if (forward) idx else (len - 1 - idx)];
        const hit = if (forward)
            (ev.time_s >= lo and ev.time_s <= hi and (ev.time_s > lo or t0 == 0.0))
        else
            (ev.time_s >= lo and ev.time_s <= hi and (ev.time_s < hi or t0 == c.duration_s));
        if (hit) {
            const fallback_payload = AnimationEventPayload{
                .player = player_entity,
                .clip_id = clip_id,
                .time_s = ev.time_s,
                .weight = weight,
            };
            try ctx.events.post(.{
                .name = if (ev.name.len > 0) ev.name else "animation.event",
                .payload = if (ev.payload.len > 0) ev.payload else std.mem.asBytes(&fallback_payload),
                .entity_handle = @bitCast(player_entity),
            });
        }
    }
}

fn quatMul(a: [4]f32, b: [4]f32) [4]f32 {
    return .{
        a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1],
        a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0],
        a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3],
        a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2],
    };
}

const EvalResult = struct {
    sample: clip_mod.TargetSample = .{},
    translation_weight: f32 = 0.0,
    rotation_weight: f32 = 0.0,
    scale_weight: f32 = 0.0,
};

/// Evaluates an `AnimationGraph` node for `target` (respecting `AnimationMask`, `.blend`, and `.add`).
pub fn evaluateGraphNode(
    graph: *const player_mod.AnimationGraph,
    svc: *const AnimationService,
    player_opt: ?*const player_mod.AnimationPlayer,
    node_idx: usize,
    target: clip_mod.TargetId,
    depth: usize,
) clip_mod.TargetSample {
    var memo: [player_mod.AnimationGraph.MAX_NODES]?EvalResult = @splat(null);
    return evalGraphNodeImpl(graph, svc, player_opt, node_idx, target, depth, 0, &memo).sample;
}

fn evalGraphNodeImpl(
    graph: *const player_mod.AnimationGraph,
    svc: *const AnimationService,
    player_opt: ?*const player_mod.AnimationPlayer,
    node_idx: usize,
    target: clip_mod.TargetId,
    depth: usize,
    visited_mask: u32,
    memo: *[player_mod.AnimationGraph.MAX_NODES]?EvalResult,
) EvalResult {
    if (node_idx >= graph.node_count or depth >= player_mod.AnimationGraph.MAX_NODES) return .{};
    if (memo[node_idx]) |cached| return cached;
    const bit: u32 = @as(u32, 1) << @intCast(node_idx);
    if ((visited_mask & bit) != 0) return .{};
    const next_mask = visited_mask | bit;
    const res: EvalResult = switch (graph.nodes[node_idx]) {
        .clip => |cn| blk: {
            if (!std.math.isFinite(cn.weight) or cn.weight <= 0.0) break :blk .{};
            if (cn.mask) |*m| {
                if (!m.allows(target)) break :blk .{};
            }
            const c = svc.getClip(cn.clip_id) orelse break :blk .{};
            var t: f32 = 0.0;
            var act_w: f32 = 1.0;
            if (player_opt) |pl| {
                var found = false;
                for (pl.active[0..pl.active_count]) |act| {
                    if (act.clip_id == cn.clip_id) {
                        if (!std.math.isFinite(act.weight) or act.weight <= 0.0) break :blk .{};
                        t = act.seek_time;
                        act_w = act.weight;
                        found = true;
                        break;
                    }
                }
                if (!found) break :blk .{};
            }
            const s = c.sampleTarget(target, t);
            const eff_w = cn.weight * act_w;
            break :blk .{
                .sample = s,
                .translation_weight = if (s.has_translation) eff_w else 0.0,
                .rotation_weight = if (s.has_rotation) eff_w else 0.0,
                .scale_weight = if (s.has_scale) eff_w else 0.0,
            };
        },
        .blend => |bn| blk: {
            const ra = evalGraphNodeImpl(graph, svc, player_opt, bn.a, target, depth + 1, next_mask, memo);
            const rb = evalGraphNodeImpl(graph, svc, player_opt, bn.b, target, depth + 1, next_mask, memo);
            const bw = std.math.clamp(bn.weight, 0.0, 1.0);
            const sa = ra.sample;
            const sb = rb.sample;
            var out = clip_mod.TargetSample{};

            const tw_a = ra.translation_weight * (1.0 - bw);
            const tw_b = rb.translation_weight * bw;
            const tw_total = tw_a + tw_b;
            if (tw_total > 0.0) {
                out.has_translation = true;
                if (tw_b <= 0.0) {
                    out.translation = sa.translation;
                } else if (tw_a <= 0.0) {
                    out.translation = sb.translation;
                } else {
                    const wt = tw_b / tw_total;
                    out.translation = .{
                        sa.translation[0] + (sb.translation[0] - sa.translation[0]) * wt,
                        sa.translation[1] + (sb.translation[1] - sa.translation[1]) * wt,
                        sa.translation[2] + (sb.translation[2] - sa.translation[2]) * wt,
                    };
                }
            }

            const rw_a = ra.rotation_weight * (1.0 - bw);
            const rw_b = rb.rotation_weight * bw;
            const rw_total = rw_a + rw_b;
            if (rw_total > 0.0) {
                out.has_rotation = true;
                if (rw_b <= 0.0) {
                    out.rotation = sa.rotation;
                } else if (rw_a <= 0.0) {
                    out.rotation = sb.rotation;
                } else {
                    out.rotation = clip_mod.slerp(sa.rotation, sb.rotation, rw_b / rw_total);
                }
            }

            const sw_a = ra.scale_weight * (1.0 - bw);
            const sw_b = rb.scale_weight * bw;
            const sw_total = sw_a + sw_b;
            if (sw_total > 0.0) {
                out.has_scale = true;
                if (sw_b <= 0.0) {
                    out.scale = sa.scale;
                } else if (sw_a <= 0.0) {
                    out.scale = sb.scale;
                } else {
                    const ws = sw_b / sw_total;
                    out.scale = .{
                        sa.scale[0] + (sb.scale[0] - sa.scale[0]) * ws,
                        sa.scale[1] + (sb.scale[1] - sa.scale[1]) * ws,
                        sa.scale[2] + (sb.scale[2] - sa.scale[2]) * ws,
                    };
                }
            }

            break :blk .{
                .sample = out,
                .translation_weight = tw_total,
                .rotation_weight = rw_total,
                .scale_weight = sw_total,
            };
        },
        .add => |an| blk: {
            const r_base = evalGraphNodeImpl(graph, svc, player_opt, an.base, target, depth + 1, next_mask, memo);
            if (!std.math.isFinite(an.weight) or an.weight == 0.0) break :blk r_base;
            const r_add = evalGraphNodeImpl(graph, svc, player_opt, an.additive, target, depth + 1, next_mask, memo);
            var base = r_base.sample;
            const add_s = r_add.sample;
            const wt = an.weight * r_add.translation_weight;
            if (add_s.has_translation and base.has_translation and std.math.isFinite(wt) and wt > 0.0) {
                base.translation = .{
                    base.translation[0] + add_s.translation[0] * wt,
                    base.translation[1] + add_s.translation[1] * wt,
                    base.translation[2] + add_s.translation[2] * wt,
                };
            }
            const wr = an.weight * r_add.rotation_weight;
            if (add_s.has_rotation and base.has_rotation and std.math.isFinite(wr) and wr > 0.0) {
                const scaled_rot = clip_mod.slerp(.{ 0, 0, 0, 1 }, add_s.rotation, std.math.clamp(wr, 0.0, 1.0));
                base.rotation = quatMul(base.rotation, scaled_rot);
            }
            const ws = an.weight * r_add.scale_weight;
            if (add_s.has_scale and base.has_scale and std.math.isFinite(ws) and ws > 0.0) {
                base.scale = .{
                    base.scale[0] + (add_s.scale[0] - 1.0) * ws,
                    base.scale[1] + (add_s.scale[1] - 1.0) * ws,
                    base.scale[2] + (add_s.scale[2] - 1.0) * ws,
                };
            }
            break :blk .{
                .sample = base,
                .translation_weight = r_base.translation_weight,
                .rotation_weight = r_base.rotation_weight,
                .scale_weight = r_base.scale_weight,
            };
        },
    };
    memo[node_idx] = res;
    return res;
}

fn applyClock(ctx: *engine.SystemContext, clock: player_mod.AnimationClock) !void {
    const svc = ctx.resources.get(AnimationService) orelse return;
    try applyMorphWeights(ctx, svc, clock);

    var q = try ctx.query(.{
        .read = .{player_mod.AnimationTarget},
        .write = .{LocalTransform3D},
    });
    defer q.deinit();
    // Targets of one player are usually adjacent, so the player lookups of the previous row are reused. The
    // query writes only `LocalTransform3D`, so the component pointers stay valid for the whole iteration.
    var cached_owner: ?engine.EntityHandle = null;
    var cached_player: ?*const player_mod.AnimationPlayer = null;
    var cached_graph: ?*const player_mod.AnimationGraph = null;
    while (q.next()) |row| {
        const target = row.read(player_mod.AnimationTarget);
        if (cached_owner == null or !std.meta.eql(cached_owner.?, target.player)) {
            cached_owner = target.player;
            cached_player = ctx.world.getConst(target.player, player_mod.AnimationPlayer);
            cached_graph = if (cached_player != null) ctx.world.getConst(target.player, player_mod.AnimationGraph) else null;
        }
        const player = cached_player orelse continue;
        if (player.clock != clock) continue;

        if (player.active_count == 0) continue;

        if (cached_graph) |graph| {
            if (graph.node_count > 0) {
                const root_node = graph.output_node orelse (graph.node_count - 1);
                const s = evaluateGraphNode(graph, svc, player, root_node, target.id, 0);
                const lxf = row.write(LocalTransform3D);
                if (s.has_translation) lxf.translation = s.translation;
                if (s.has_rotation) lxf.rotation = s.rotation;
                if (s.has_scale) lxf.scale = s.scale;
                continue;
            }
        }

        if (player.blend_mode == .from_rest) {
            const rest = restPoseOf(ctx.world, row.entity);
            const res = blendFromRest(svc, player, target.id, rest) orelse continue;
            const lxf = row.write(LocalTransform3D);
            if (res.has_translation) lxf.translation = res.pose.translation;
            if (res.has_rotation) lxf.rotation = res.pose.rotation;
            if (res.has_scale) lxf.scale = res.pose.scale;
            continue;
        }

        var sum_t = [3]f32{ 0, 0, 0 };
        var w_t: f32 = 0.0;
        var sum_s = [3]f32{ 0, 0, 0 };
        var w_s: f32 = 0.0;
        var acc_r = [4]f32{ 0, 0, 0, 1 };
        var w_r: f32 = 0.0;

        for (player.active[0..player.active_count]) |act| {
            // `advanceClock` sanitizes weights only on frames that advance, so a zero-length frame can still
            // see a non-finite weight here; an infinite one would turn the blend into inf / inf = NaN.
            if (!std.math.isFinite(act.weight) or act.weight <= 0.0) continue;
            const c = svc.getClip(act.clip_id) orelse continue;
            const sample = c.sampleTarget(target.id, act.seek_time);

            if (sample.has_translation) {
                sum_t[0] += sample.translation[0] * act.weight;
                sum_t[1] += sample.translation[1] * act.weight;
                sum_t[2] += sample.translation[2] * act.weight;
                w_t += act.weight;
            }
            if (sample.has_scale) {
                sum_s[0] += sample.scale[0] * act.weight;
                sum_s[1] += sample.scale[1] * act.weight;
                sum_s[2] += sample.scale[2] * act.weight;
                w_s += act.weight;
            }
            if (sample.has_rotation) {
                if (w_r == 0.0) {
                    acc_r = sample.rotation;
                    w_r = act.weight;
                } else {
                    const blend_alpha = act.weight / (w_r + act.weight);
                    acc_r = clip_mod.slerp(acc_r, sample.rotation, blend_alpha);
                    w_r += act.weight;
                }
            }
        }

        const lxf = row.write(LocalTransform3D);
        if (w_t > 0.0) {
            lxf.translation = .{ sum_t[0] / w_t, sum_t[1] / w_t, sum_t[2] / w_t };
        }
        if (w_r > 0.0) {
            lxf.rotation = acc_r;
        }
        if (w_s > 0.0) {
            lxf.scale = .{ sum_s[0] / w_s, sum_s[1] / w_s, sum_s[2] / w_s };
        }
    }
}

/// Rest pose of `entity` from its `AnimationRestPose`, or the identity TRS when it has none.
fn restPoseOf(world: *engine.World, entity: engine.EntityHandle) pose_mod.BonePose {
    const rp = world.getConst(entity, player_mod.AnimationRestPose) orelse return pose_mod.BonePose.identity;
    return .{ .translation = rp.translation, .rotation = rp.rotation, .scale = rp.scale };
}

/// Clip weight as used by `.from_rest` blending: non-finite and negative weights count as `0.0`.
fn fromRestWeight(weight: f32) f32 {
    return if (std.math.isFinite(weight) and weight > 0.0) weight else 0.0;
}

const FromRestResult = struct {
    pose: pose_mod.BonePose,
    has_translation: bool = false,
    has_rotation: bool = false,
    has_scale: bool = false,
};

/// Blends the active clips of a `.from_rest` player for `target_id` on top of `rest`.
///
/// Every registered active clip counts toward the total weight `w`; a clip without a track for a property
/// contributes the rest value of that property. The weighted average is then blended from `rest` by
/// `min(w, 1)`. Returns `null` when no active clip animates any TRS property of `target_id`.
fn blendFromRest(
    svc: *const AnimationService,
    player: *const player_mod.AnimationPlayer,
    target_id: clip_mod.TargetId,
    rest: pose_mod.BonePose,
) ?FromRestResult {
    var out = FromRestResult{ .pose = rest };
    var samples: [player_mod.AnimationPlayer.MAX_ACTIVE]clip_mod.TargetSample = undefined;
    var weights: [player_mod.AnimationPlayer.MAX_ACTIVE]f32 = undefined;
    var n: usize = 0;
    var total_w: f32 = 0.0;
    for (player.active[0..player.active_count]) |act| {
        const c = svc.getClip(act.clip_id) orelse continue;
        const sample = c.sampleTarget(target_id, act.seek_time);
        out.has_translation = out.has_translation or sample.has_translation;
        out.has_rotation = out.has_rotation or sample.has_rotation;
        out.has_scale = out.has_scale or sample.has_scale;
        samples[n] = sample;
        weights[n] = fromRestWeight(act.weight);
        total_w += weights[n];
        n += 1;
    }
    if (!out.has_translation and !out.has_rotation and !out.has_scale) return null;
    if (total_w <= 0.0) return out;

    var avg = rest;
    var sum_t = [3]f32{ 0, 0, 0 };
    var sum_s = [3]f32{ 0, 0, 0 };
    var w_r: f32 = 0.0;
    for (samples[0..n], weights[0..n]) |sample, w| {
        if (w <= 0.0) continue;
        const t = if (sample.has_translation) sample.translation else rest.translation;
        const sc = if (sample.has_scale) sample.scale else rest.scale;
        const r = if (sample.has_rotation) sample.rotation else rest.rotation;
        for (0..3) |k| {
            sum_t[k] += t[k] * w;
            sum_s[k] += sc[k] * w;
        }
        // Incremental weighted slerp: after each step `avg.rotation` is the weighted average so far.
        avg.rotation = if (w_r == 0.0) pose_mod.normalizeQuat(r) else pose_mod.slerpShortestPath(avg.rotation, r, w / (w_r + w));
        w_r += w;
    }
    avg.translation = .{ sum_t[0] / total_w, sum_t[1] / total_w, sum_t[2] / total_w };
    avg.scale = .{ sum_s[0] / total_w, sum_s[1] / total_w, sum_s[2] / total_w };
    // A total weight of at least 1 is normalized; below 1 the remainder stays at the rest pose.
    out.pose = if (total_w >= 1.0) avg else pose_mod.blendPose(rest, avg, total_w);
    return out;
}

/// Writes blended morph target weights of the active clips of `clock` players into `MorphWeights`.
fn applyMorphWeights(ctx: *engine.SystemContext, svc: *const AnimationService, clock: player_mod.AnimationClock) !void {
    const max = player_mod.MorphWeights.MAX_WEIGHTS;
    var q = try ctx.query(.{
        .read = .{player_mod.AnimationTarget},
        .write = .{player_mod.MorphWeights},
    });
    defer q.deinit();
    while (q.next()) |row| {
        const target = row.read(player_mod.AnimationTarget);
        const player = ctx.world.getConst(target.player, player_mod.AnimationPlayer) orelse continue;
        if (player.clock != clock or player.active_count == 0) continue;

        var sums: [max]f32 = @splat(0.0);
        var totals: [max]f32 = @splat(0.0);
        var sample: [max]f32 = undefined;
        var animated: usize = 0;
        if (player.blend_mode == .from_rest) {
            // Clips of any weight mark a morph as driven; clips missing a morph contribute its rest weight.
            var total_w: f32 = 0.0;
            for (player.active[0..player.active_count]) |act| {
                const c = svc.getClip(act.clip_id) orelse continue;
                const w = fromRestWeight(act.weight);
                total_w += w;
                const n = c.sampleWeights(target.id, act.seek_time, &sample);
                for (0..n) |k| {
                    sums[k] += sample[k] * w;
                    totals[k] += w;
                }
                animated = @max(animated, n);
            }
            if (animated == 0) continue;

            const mw = row.write(player_mod.MorphWeights);
            for (0..animated) |k| {
                const rest = mw.rest_weights[k];
                if (total_w <= 0.0) {
                    mw.weights[k] = rest;
                    continue;
                }
                const avg = (sums[k] + (total_w - totals[k]) * rest) / total_w;
                mw.weights[k] = if (total_w >= 1.0) avg else rest + (avg - rest) * total_w;
            }
            mw.count = @max(mw.count, animated);
            continue;
        }
        for (player.active[0..player.active_count]) |act| {
            if (!std.math.isFinite(act.weight) or act.weight <= 0.0) continue;
            const c = svc.getClip(act.clip_id) orelse continue;
            const n = c.sampleWeights(target.id, act.seek_time, &sample);
            for (0..n) |k| {
                sums[k] += sample[k] * act.weight;
                totals[k] += act.weight;
            }
            animated = @max(animated, n);
        }
        if (animated == 0) continue;

        const mw = row.write(player_mod.MorphWeights);
        for (0..animated) |k| {
            if (totals[k] > 0.0) mw.weights[k] = sums[k] / totals[k];
        }
        mw.count = @max(mw.count, animated);
    }
}

/// Advances `.frame`-clock animation players and state machines by `ctx.dt` seconds.
pub fn animationAdvanceFrameSystem(ctx: *engine.SystemContext) !void {
    try advanceClock(ctx, .frame, ctx.dt);
}

/// Evaluates and applies `.frame`-clock animations onto target `LocalTransform3D` and `MorphWeights` components.
pub fn animationApplyFrameSystem(ctx: *engine.SystemContext) !void {
    try applyClock(ctx, .frame);
}

/// Advances `.fixed`-clock animation players and state machines by `ctx.fixedDeltaSeconds()` seconds.
pub fn animationAdvanceFixedSystem(ctx: *engine.SystemContext) !void {
    try advanceClock(ctx, .fixed, ctx.fixedDeltaSeconds());
}

/// Evaluates and applies `.fixed`-clock animations onto target `LocalTransform3D` and `MorphWeights` components.
pub fn animationApplyFixedSystem(ctx: *engine.SystemContext) !void {
    try applyClock(ctx, .fixed);
}

const TargetRestEntry = struct {
    target_id: clip_mod.TargetId,
    rest_pose: pose_mod.BonePose,
};

fn parentBoneIndex(binding: *const SkeletonBinding, bone_idx: usize) ?usize {
    const parent = binding.parent_entities.items[bone_idx] orelse return null;
    for (binding.entities.items, 0..) |entity, index| {
        if (std.meta.eql(entity, parent)) return index;
    }
    return null;
}

/// Wraps or clamps a state time into the clip. Takes f64 so long-running state times keep sub-frame precision.
fn wrapClipTime(c: *const clip_mod.AnimationClip, time_s: f64, looping: bool) f32 {
    if (!std.math.isFinite(c.duration_s) or c.duration_s <= 0.0) return 0.0;
    if (!std.math.isFinite(time_s)) return 0.0;
    if (looping) {
        var t = @mod(time_s, @as(f64, c.duration_s));
        if (t < 0.0) t += c.duration_s;
        return @floatCast(t);
    }
    return @floatCast(std.math.clamp(time_s, 0.0, @as(f64, c.duration_s)));
}

/// Number of clip loops crossed between two state times, clamped so the result fits `i32`.
fn rootLoopDelta(prev_time: f64, curr_time: f64, duration_s: f32) i32 {
    if (!std.math.isFinite(duration_s) or duration_s <= 0.0) return 0;
    if (!std.math.isFinite(prev_time) or !std.math.isFinite(curr_time)) return 0;
    const limit: f64 = 1_073_741_824.0; // 2^30, so the difference of two clamped values fits i32.
    const prev_loop: i32 = @intFromFloat(std.math.clamp(@floor(prev_time / duration_s), -limit, limit));
    const curr_loop: i32 = @intFromFloat(std.math.clamp(@floor(curr_time / duration_s), -limit, limit));
    return curr_loop - prev_loop;
}

fn sampleClipIntoPose(
    svc: *const AnimationService,
    clip_id: u64,
    time_s: f64,
    looping: bool,
    out_pose: *pose_mod.PoseBuffer,
) void {
    out_pose.resetToRest();
    const c = svc.getClip(clip_id) orelse return;
    const t = wrapClipTime(c, time_s, looping);
    for (0..out_pose.bone_count) |b| {
        const tid = out_pose.target_ids[b];
        const s = c.sampleTarget(tid, t);
        if (!s.has_translation and !s.has_rotation and !s.has_scale) continue;
        var bp = out_pose.rest_poses[b];
        if (s.has_translation) bp.translation = s.translation;
        if (s.has_rotation) bp.rotation = s.rotation;
        if (s.has_scale) bp.scale = s.scale;
        out_pose.setPose(b, bp);
    }
}

fn findBlendSpace1D(controller: *const assets_mod.AnimationControllerAsset, id: u32) ?*const blend_space_mod.BlendSpace1D {
    for (controller.blend_spaces_1d) |*bs| {
        if (bs.id == id) return bs;
    }
    return null;
}

fn findBlendSpace2D(controller: *const assets_mod.AnimationControllerAsset, id: u32) ?*const blend_space_mod.BlendSpace2D {
    for (controller.blend_spaces_2d) |*bs| {
        if (bs.id == id) return bs;
    }
    return null;
}

fn sampleStateIntoPose(
    svc: *const AnimationService,
    controller: *const assets_mod.AnimationControllerAsset,
    sm: *const state_machine_mod.AnimationStateMachine,
    params: *const parameters_mod.ParameterSet,
    state_id: u32,
    state_time: f64,
    out_pose: *pose_mod.PoseBuffer,
    scratch: *pose_mod.PoseBuffer,
) void {
    out_pose.resetToRest();
    const st = sm.findState(state_id) orelse return;
    switch (st.kind) {
        .clip => |cid| {
            sampleClipIntoPose(svc, cid, state_time, st.looping, out_pose);
        },
        .blend_space_1d => |bs_id| {
            const bs = findBlendSpace1D(controller, bs_id) orelse return;
            const axis_val: f32 = if (bs.param_x_id != 0) (params.getFloat(bs.param_x_id) orelse 0.0) else 0.0;
            const res = bs.evaluate(axis_val);
            if (!res.valid) return;
            sampleClipIntoPose(svc, res.clip_a, state_time, st.looping, out_pose);
            if (res.clip_b != res.clip_a and res.weight > 0.0) {
                sampleClipIntoPose(svc, res.clip_b, state_time, st.looping, scratch);
                out_pose.blendWith(scratch, res.weight);
            }
        },
        .blend_space_2d => |bs_id| {
            const bs = findBlendSpace2D(controller, bs_id) orelse return;
            const vx: f32 = if (bs.param_x_id != 0) (params.getFloat(bs.param_x_id) orelse 0.0) else 0.0;
            const vy: f32 = if (bs.param_y_id != 0) (params.getFloat(bs.param_y_id) orelse 0.0) else 0.0;
            const res = bs.evaluate(vx, vy);
            if (res.count == 0) return;
            sampleClipIntoPose(svc, res.clips[0].clip_id, state_time, st.looping, out_pose);
            var running_w: f32 = res.clips[0].weight;
            for (1..res.count) |k| {
                const wc = res.clips[k];
                if (wc.weight <= 0.0) continue;
                sampleClipIntoPose(svc, wc.clip_id, state_time, st.looping, scratch);
                const next_total = running_w + wc.weight;
                if (next_total > 0.0) {
                    out_pose.blendWith(scratch, wc.weight / next_total);
                }
                running_w = next_total;
            }
        },
    }
}

fn evaluateRuntimePose(
    svc: *const AnimationService,
    controller: *const assets_mod.AnimationControllerAsset,
    sm: *const state_machine_mod.AnimationStateMachine,
    sm_rt: *const state_machine_mod.StateMachineRuntime,
    params: *const parameters_mod.ParameterSet,
    interrupted_pose: ?*const pose_mod.PoseBuffer,
    out_pose: *pose_mod.PoseBuffer,
    from_pose: *pose_mod.PoseBuffer,
    to_pose: *pose_mod.PoseBuffer,
    scratch: *pose_mod.PoseBuffer,
) !void {
    sampleStateIntoPose(svc, controller, sm, params, sm_rt.current_state, sm_rt.exactStateTime(), to_pose, scratch);
    if (sm_rt.active_transition != null) {
        if (interrupted_pose) |ip| {
            try from_pose.copyFrom(ip);
        } else if (sm_rt.prev_state) |ps| {
            const prev_t = if (sm_rt.transition_mode == .crossfade) sm_rt.prev_state_time else sm_rt.exit_pose_time;
            sampleStateIntoPose(svc, controller, sm, params, ps, prev_t, from_pose, scratch);
        } else {
            try from_pose.copyFrom(to_pose);
        }
        const alpha = sm_rt.transitionAlpha();
        from_pose.blendWith(to_pose, alpha);
        try out_pose.copyFrom(from_pose);
    } else {
        try out_pose.copyFrom(to_pose);
    }
}

fn emitStateClipEvents(
    ctx: *engine.SystemContext,
    svc: *const AnimationService,
    controller: *const assets_mod.AnimationControllerAsset,
    sm: *const state_machine_mod.AnimationStateMachine,
    params: *const parameters_mod.ParameterSet,
    entity: engine.EntityHandle,
    state_id: u32,
    t_prev_raw: f32,
    t_curr_raw: f32,
    weight: f32,
) !void {
    const st = sm.findState(state_id) orelse return;
    if (!std.math.isFinite(t_prev_raw) or !std.math.isFinite(t_curr_raw)) return;
    if (t_curr_raw == t_prev_raw) return;
    const cid: u64 = switch (st.kind) {
        .clip => |c| c,
        .blend_space_1d => |bs_id| blk: {
            const bs = findBlendSpace1D(controller, bs_id) orelse return;
            const val = if (bs.param_x_id != 0) (params.getFloat(bs.param_x_id) orelse 0.0) else 0.0;
            const res = bs.evaluate(val);
            if (!res.valid) return;
            break :blk if (res.weight >= 0.5) res.clip_b else res.clip_a;
        },
        .blend_space_2d => |bs_id| blk: {
            const bs = findBlendSpace2D(controller, bs_id) orelse return;
            const vx = if (bs.param_x_id != 0) (params.getFloat(bs.param_x_id) orelse 0.0) else 0.0;
            const vy = if (bs.param_y_id != 0) (params.getFloat(bs.param_y_id) orelse 0.0) else 0.0;
            const res = bs.evaluate(vx, vy);
            if (res.count == 0) return;
            break :blk res.clips[0].clip_id;
        },
    };
    const c = svc.getClip(cid) orelse return;
    if (!std.math.isFinite(c.duration_s) or c.duration_s <= 0.0 or c.events.items.len == 0) return;

    if (st.looping) {
        const duration: f64 = c.duration_s;
        const prev_loop = @floor(@as(f64, t_prev_raw) / duration);
        const curr_loop = @floor(@as(f64, t_curr_raw) / duration);
        const t0 = wrapClipTime(c, t_prev_raw, true);
        const t1 = wrapClipTime(c, t_curr_raw, true);
        if (t_curr_raw > t_prev_raw) {
            if (curr_loop == prev_loop) {
                try emitCrossedEvents(ctx, entity, cid, c, t0, t1, weight);
            } else {
                try emitCrossedEvents(ctx, entity, cid, c, t0, c.duration_s, weight);
                const full = boundedFullLoops(curr_loop - prev_loop);
                for (0..full) |_| {
                    try emitCrossedEvents(ctx, entity, cid, c, 0.0, c.duration_s, weight);
                }
                // See advanceClock: a wrap landing exactly on t=0 leaves the t=0 events to the next step.
                if (t1 > 0.0) {
                    try emitCrossedEvents(ctx, entity, cid, c, 0.0, t1, weight);
                }
            }
        } else {
            if (curr_loop == prev_loop) {
                try emitCrossedEvents(ctx, entity, cid, c, t0, t1, weight);
            } else {
                if (t0 > 0.0) {
                    try emitCrossedEvents(ctx, entity, cid, c, t0, 0.0, weight);
                }
                const full = boundedFullLoops(prev_loop - curr_loop);
                for (0..full) |_| {
                    try emitCrossedEvents(ctx, entity, cid, c, c.duration_s, 0.0, weight);
                }
                if (t1 < c.duration_s) {
                    try emitCrossedEvents(ctx, entity, cid, c, c.duration_s, t1, weight);
                }
            }
        }
    } else {
        const t0 = std.math.clamp(t_prev_raw, 0.0, c.duration_s);
        const t1 = std.math.clamp(t_curr_raw, 0.0, c.duration_s);
        if (t1 != t0) {
            try emitCrossedEvents(ctx, entity, cid, c, t0, t1, weight);
        }
    }
}

fn boundedFullLoops(loop_delta: f64) usize {
    if (!std.math.isFinite(loop_delta) or loop_delta <= 1.0) return 0;
    return @intFromFloat(@min(loop_delta - 1.0, 16.0));
}

fn buildTopoOrder(
    world: *const engine.World,
    allocator: std.mem.Allocator,
    binding: *SkeletonBinding,
) !void {
    const n = binding.entities.items.len;
    binding.topo_order.clearRetainingCapacity();
    if (n == 0) return;
    try binding.topo_order.ensureTotalCapacity(allocator, n);

    var entity_to_idx: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer entity_to_idx.deinit(allocator);
    try entity_to_idx.ensureTotalCapacity(allocator, @intCast(n));
    for (binding.entities.items, 0..) |ent, i| {
        entity_to_idx.putAssumeCapacity(@bitCast(ent), i);
    }

    // 0 = unvisited, 1 = visiting (cycle guard), 2 = visited
    const state = try allocator.alloc(u8, n);
    defer allocator.free(state);
    @memset(state, 0);

    const StackItem = struct { idx: usize, expanded: bool };
    var stack: std.ArrayListUnmanaged(StackItem) = .empty;
    defer stack.deinit(allocator);

    for (0..n) |start| {
        if (state[start] != 0) continue;
        try stack.append(allocator, .{ .idx = start, .expanded = false });
        while (stack.items.len > 0) {
            const top = stack.items[stack.items.len - 1];
            if (top.expanded) {
                _ = stack.pop();
                if (state[top.idx] != 2) {
                    state[top.idx] = 2;
                    binding.topo_order.appendAssumeCapacity(top.idx);
                }
                continue;
            }
            if (state[top.idx] != 0) {
                _ = stack.pop();
                continue;
            }
            state[top.idx] = 1;
            stack.items[stack.items.len - 1].expanded = true;

            const ent = binding.entities.items[top.idx];
            if (scene.graph.parentView(world, ent)) |p| {
                const p_key: u64 = @bitCast(p.entity);
                if (entity_to_idx.get(p_key)) |p_idx| {
                    if (state[p_idx] == 0) {
                        try stack.append(allocator, .{ .idx = p_idx, .expanded = false });
                    }
                }
            }
        }
    }
}

fn syncRuntimeBones(
    world: *const engine.World,
    allocator: std.mem.Allocator,
    rt: *AnimationService.AnimatorRuntime,
    targets: []const TargetGatherEntry,
) !void {
    var changed = (targets.len != rt.binding.entities.items.len or
        targets.len != rt.binding.parent_entities.items.len);
    if (!changed) {
        for (targets, rt.binding.entities.items, rt.binding.target_ids.items, rt.binding.parent_entities.items) |entry, ent, tid, prev_parent| {
            const cur_parent: ?engine.EntityHandle = if (scene.graph.parentView(world, ent)) |p| p.entity else null;
            if (!std.meta.eql(entry.entity, ent) or entry.target_id != tid or !std.meta.eql(cur_parent, prev_parent)) {
                changed = true;
                break;
            }
        }
    }
    if (!changed) return;

    // Invalidate any mid-transition interrupted pose snapshots when bone topology changes.
    for (&rt.interrupted_poses) |*ip| {
        if (ip.*) |*buf| {
            buf.deinit();
            ip.* = null;
        }
    }
    rt.has_interrupted_pose = @splat(false);

    // Preserve previously captured rest poses only when both TargetId AND EntityHandle match
    // so a new entity reusing a TargetId captures its own rest pose.
    var new_rests: std.ArrayList(pose_mod.BonePose) = .empty;
    defer new_rests.deinit(allocator);
    try new_rests.ensureTotalCapacity(allocator, targets.len);
    for (targets) |entry| {
        const rest = if (rt.binding.target_map.get(entry.target_id)) |old_idx| blk: {
            if (std.meta.eql(rt.binding.entities.items[old_idx], entry.entity)) {
                break :blk rt.binding.rest_poses.items[old_idx];
            }
            break :blk entry.rest_pose;
        } else entry.rest_pose;
        new_rests.appendAssumeCapacity(rest);
    }

    try rt.binding.entities.ensureTotalCapacity(allocator, targets.len);
    try rt.binding.target_ids.ensureTotalCapacity(allocator, targets.len);
    try rt.binding.rest_poses.ensureTotalCapacity(allocator, targets.len);
    try rt.binding.target_map.ensureTotalCapacity(allocator, @intCast(targets.len));
    try rt.binding.parent_entities.ensureTotalCapacity(allocator, targets.len);

    rt.binding.entities.clearRetainingCapacity();
    rt.binding.target_ids.clearRetainingCapacity();
    rt.binding.parent_entities.clearRetainingCapacity();
    for (targets) |entry| {
        rt.binding.entities.appendAssumeCapacity(entry.entity);
        rt.binding.target_ids.appendAssumeCapacity(entry.target_id);
        const cur_parent: ?engine.EntityHandle = if (scene.graph.parentView(world, entry.entity)) |p| p.entity else null;
        rt.binding.parent_entities.appendAssumeCapacity(cur_parent);
    }

    rt.binding.rest_poses.clearRetainingCapacity();
    rt.binding.rest_poses.appendSliceAssumeCapacity(new_rests.items);

    rt.binding.target_map.clearRetainingCapacity();
    for (targets, 0..) |entry, idx| {
        rt.binding.target_map.putAssumeCapacity(entry.target_id, idx);
    }

    try buildTopoOrder(world, allocator, &rt.binding);

    try rt.ensureBoneCount(targets.len);
    for (targets, 0..) |entry, idx| {
        const rest = rt.binding.rest_poses.items[idx];
        const parent_idx = parentBoneIndex(&rt.binding, idx);
        rt.pose_buffer.setTargetId(idx, entry.target_id);
        rt.pose_buffer.setRestPose(idx, rest);
        rt.pose_buffer.setParentIndex(idx, parent_idx);
        rt.layer_pose.setTargetId(idx, entry.target_id);
        rt.layer_pose.setRestPose(idx, rest);
        rt.layer_pose.setParentIndex(idx, parent_idx);
        rt.from_pose.setTargetId(idx, entry.target_id);
        rt.from_pose.setRestPose(idx, rest);
        rt.from_pose.setParentIndex(idx, parent_idx);
        rt.to_pose.setTargetId(idx, entry.target_id);
        rt.to_pose.setRestPose(idx, rest);
        rt.to_pose.setParentIndex(idx, parent_idx);
        rt.blend_pose_a.setTargetId(idx, entry.target_id);
        rt.blend_pose_a.setRestPose(idx, rest);
        rt.blend_pose_a.setParentIndex(idx, parent_idx);
        rt.blend_pose_b.setTargetId(idx, entry.target_id);
        rt.blend_pose_b.setRestPose(idx, rest);
        rt.blend_pose_b.setParentIndex(idx, parent_idx);
    }
}

/// Advances all `Animator` ECS components: steps per-layer state machines, handles transition
/// interruption composite pose snapshotting, samples clips and blend spaces, composes
/// `.override` and `.additive` layers with masks, extracts root motion, and emits clip events.
///
/// A graph that cannot run (unknown or already bound handle, evaluation error) is skipped for that Animator only: it
/// keeps its controller pose, the failure is logged once and `AnimationService.graphFailure` returns it. Running out of
/// memory still fails the system.
pub fn animatorAdvanceSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(AnimationService) orelse return;

    // Clean up runtimes for removed or despawned Animator entities.
    var rem = ctx.removedSince(assets_mod.Animator);
    while (rem.next()) |entity| {
        try svc.removed_animators.put(svc.allocator, @bitCast(entity), {});
        svc.removeAnimatorRuntime(entity);
    }
    svc.releaseRemovedAnimatorGraphs(ctx.world);

    // Reuse scratch_gather across frames for zero steady-state allocations.
    var sit = svc.scratch_gather.valueIterator();
    while (sit.next()) |list| list.clearRetainingCapacity();
    {
        var tq = try ctx.query(.{
            .read = .{player_mod.AnimationTarget},
            .optional = .{LocalTransform3D},
        });
        defer tq.deinit();
        // Targets of one rig are usually adjacent: reuse the previous row's Animator check and gather list.
        // `cached_list` is only reused for the owner that inserted it, before any other insertion.
        var cached_owner: ?engine.EntityHandle = null;
        var cached_list: ?*std.ArrayList(TargetGatherEntry) = null;
        while (tq.next()) |trow| {
            const target = trow.read(player_mod.AnimationTarget);
            if (cached_owner == null or !std.meta.eql(cached_owner.?, target.player)) {
                cached_owner = target.player;
                cached_list = null;
                if (ctx.world.getConst(target.player, assets_mod.Animator) != null) {
                    const owner_key: u64 = @bitCast(target.player);
                    const gop = try svc.scratch_gather.getOrPut(svc.allocator, owner_key);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    cached_list = gop.value_ptr;
                }
            }
            const list = cached_list orelse continue;
            const rest: pose_mod.BonePose = if (trow.optional(LocalTransform3D)) |lxf|
                .{
                    .translation = lxf.translation,
                    .rotation = lxf.rotation,
                    .scale = lxf.scale,
                }
            else
                pose_mod.BonePose.identity;
            try list.append(svc.allocator, .{
                .entity = trow.entity,
                .target_id = target.id,
                .rest_pose = rest,
            });
        }
    }

    const dt = if (std.math.isFinite(ctx.dt) and ctx.dt >= 0.0) ctx.dt else 0.0;

    var q = try ctx.query(.{
        .write = .{assets_mod.Animator},
    });
    defer q.deinit();

    while (q.next()) |row| {
        const anim = row.write(assets_mod.Animator);
        anim.root_motion = root_motion_mod.RootMotionDelta.zero;
        if (!anim.enabled) continue;
        const controller = svc.getController(anim.controller_id) orelse continue;
        const rt = try svc.getOrCreateAnimatorRuntime(row.entity);

        const entity_key: u64 = @bitCast(row.entity);
        const gathered_items: []const TargetGatherEntry = if (svc.scratch_gather.get(entity_key)) |list|
            list.items
        else
            &.{};
        try syncRuntimeBones(ctx.world, svc.allocator, rt, gathered_items);

        if (rt.initialized_controller_id != anim.controller_id) {
            if (rt.initialized_controller_id != 0) {
                _ = svc.releaseController(rt.initialized_controller_id);
                anim.layer_count = 0;
                anim.params = .{};
                rt.has_interrupted_pose = @splat(false);
                rt.root_extractors = @splat(.{});
            }
            _ = svc.retainController(anim.controller_id);
            for (controller.parameters) |pdef| {
                if (anim.params.getValue(pdef.id) == null) {
                    anim.params.register(pdef) catch {};
                }
            }
            if (anim.layer_count == 0) {
                anim.layer_count = @min(controller.state_machines.len, assets_mod.Animator.MAX_LAYERS);
                for (0..anim.layer_count) |li| {
                    anim.layers[li].state_machine = state_machine_mod.StateMachineRuntime.init(&controller.state_machines[li]);
                }
            }
            rt.initialized_controller_id = anim.controller_id;
        }

        const eff_dt = if (anim.paused) 0.0 else dt;
        rt.pose_buffer.resetToRest();

        const layer_count = @min(anim.layer_count, controller.state_machines.len);
        var graph_transition_contexts: [assets_mod.Animator.MAX_LAYERS]?graph_instance_mod.GraphInstance.TransitionContext = @splat(null);
        for (0..layer_count) |li| {
            const layer = &anim.layers[li];
            const sm = &controller.state_machines[li];
            const sm_rt = &layer.state_machine;

            const was_in_transition = (sm_rt.active_transition != null);
            const prev_state_id = sm_rt.current_state;
            const prev_state_time = sm_rt.exactStateTime();

            if (was_in_transition) {
                const ip_ptr: ?*const pose_mod.PoseBuffer = if (rt.has_interrupted_pose[li])
                    if (rt.interrupted_poses[li]) |*buf| buf else null
                else
                    null;
                try evaluateRuntimePose(
                    svc,
                    controller,
                    sm,
                    sm_rt,
                    &anim.params,
                    ip_ptr,
                    &rt.blend_pose_a,
                    &rt.from_pose,
                    &rt.to_pose,
                    &rt.blend_pose_b,
                );
            }

            const was_interrupted = rt.has_interrupted_pose[li];
            var step_res = state_machine_mod.StepResult{};
            if (eff_dt > 0.0 or !anim.paused) {
                step_res = sm_rt.step(sm, &anim.params, eff_dt);
            }

            if (sm_rt.active_transition == null) {
                rt.has_interrupted_pose[li] = false;
            } else if (was_in_transition and
                sm_rt.prev_state == prev_state_id and sm_rt.interrupted_blend_alpha > 0.0)
            {
                try rt.snapshotInterruptedPose(svc.allocator, li, &rt.blend_pose_a);
            }

            if (sm_rt.current_state != prev_state_id) {
                rt.root_extractors[li].reset();
                if (step_res.chosen_transition) |chosen| {
                    graph_transition_contexts[li] = .{
                        .index = std.math.cast(u32, chosen.index) orelse std.math.maxInt(u32),
                        .duration_s = chosen.duration_s,
                        .mode = chosen.mode,
                    };
                }
            }

            // Emit clip events for the active state and any outgoing state interval.
            if (eff_dt > 0.0) {
                if (step_res.active_interval) |ai| {
                    try emitStateClipEvents(ctx, svc, controller, sm, &anim.params, row.entity, ai.state_id, ai.prev_time, ai.curr_time, ai.weight);
                }
                if (step_res.outgoing_interval) |oi| {
                    if (sm_rt.current_state != prev_state_id or !was_interrupted) {
                        try emitStateClipEvents(ctx, svc, controller, sm, &anim.params, row.entity, oi.state_id, oi.prev_time, oi.curr_time, oi.weight);
                    }
                }
            }

            const ip_ptr: ?*const pose_mod.PoseBuffer = if (rt.has_interrupted_pose[li])
                if (rt.interrupted_poses[li]) |*buf| buf else null
            else
                null;
            try evaluateRuntimePose(
                svc,
                controller,
                sm,
                sm_rt,
                &anim.params,
                ip_ptr,
                &rt.layer_pose,
                &rt.from_pose,
                &rt.to_pose,
                &rt.blend_pose_b,
            );

            // Root motion extraction on layer 0.
            if (li == 0) {
                const bound_root: clip_mod.TargetId = if (anim.root_bone_target != 0 and
                    rt.binding.target_map.get(anim.root_bone_target) != null) anim.root_bone_target else 0;
                if (bound_root != rt.root_extractor_target) {
                    rt.root_extractors[0].reset();
                    rt.root_extractor_target = bound_root;
                }
            }
            if (li == 0 and anim.root_bone_target != 0) {
                if (rt.binding.target_map.get(anim.root_bone_target)) |root_idx| {
                    const curr_root = rt.layer_pose.getPose(root_idx);
                    var clip_start = rt.layer_pose.rest_poses[root_idx];
                    var clip_end = rt.layer_pose.rest_poses[root_idx];
                    var dur: f32 = 0.0;
                    var looping: bool = false;
                    // Note: Exact wraparound (dur, clip_start, clip_end) is only available for
                    // single `.clip` states. For `.blend_space_1d`, `.blend_space_2d`, and
                    // crossfades, root motion is extracted from the blended root pose directly
                    // without single-clip wraparound.
                    if (sm.findState(sm_rt.current_state)) |st| {
                        looping = st.looping;
                        if (st.kind == .clip) {
                            if (svc.getClip(st.kind.clip)) |c| {
                                dur = c.duration_s;
                                const s0 = c.sampleTarget(anim.root_bone_target, 0.0);
                                const s1 = c.sampleTarget(anim.root_bone_target, c.duration_s);
                                if (s0.has_translation) clip_start.translation = s0.translation;
                                if (s0.has_rotation) clip_start.rotation = s0.rotation;
                                if (s1.has_translation) clip_end.translation = s1.translation;
                                if (s1.has_rotation) clip_end.rotation = s1.rotation;
                            }
                        }
                    }
                    anim.root_motion = if (looping)
                        rt.root_extractors[0].extractLoops(
                            curr_root,
                            rootLoopDelta(prev_state_time, sm_rt.exactStateTime(), dur),
                            clip_start,
                            clip_end,
                        )
                    else
                        rt.root_extractors[0].extract(
                            curr_root,
                            false,
                            clip_start,
                            clip_end,
                        );
                    root_motion_mod.RootMotionExtractor.zeroVisualRoot(
                        &rt.layer_pose.poses[root_idx],
                        rt.layer_pose.rest_poses[root_idx],
                    );
                }
            }

            // Compose layer onto rt.pose_buffer.
            const lw = if (std.math.isFinite(layer.weight)) std.math.clamp(layer.weight, 0.0, 1.0) else 0.0;
            if (lw <= 0.0 and li > 0) continue;
            for (0..rt.pose_buffer.bone_count) |b| {
                if (layer.mask) |*m| {
                    if (!m.allows(rt.pose_buffer.target_ids[b])) continue;
                }
                const lp = rt.layer_pose.getPose(b);
                if (li == 0) {
                    if (lw >= 1.0) {
                        rt.pose_buffer.setPose(b, lp);
                    } else if (lw > 0.0) {
                        rt.pose_buffer.setPose(b, pose_mod.blendPose(rt.pose_buffer.rest_poses[b], lp, lw));
                    }
                } else {
                    const base_p = rt.pose_buffer.getPose(b);
                    rt.pose_buffer.setPose(b, layers_mod.composeBone(layer.blend_mode, base_p, lp, rt.pose_buffer.rest_poses[b], lw));
                }
            }
        }

        // An optional graph is the final pose producer for this Animator. It runs in this same advance system,
        // exactly once, so the ordinary apply system observes the final pose without a second graph schedule.
        rt.graph_failure = null;
        if (anim.graph_handle) |handle| {
            advanceAnimatorGraph(ctx, svc, rt, anim, controller, &graph_transition_contexts, handle, row.entity, eff_dt) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => svc.recordGraphFailure(ctx.diagnostics, rt, row.entity, .{ .handle = handle, .err = err }),
            };
        }
    }
}

/// Runs the graph `handle` of one Animator over its composed controller pose. An evaluation error leaves the pose and
/// the root motion as the controller produced them.
fn advanceAnimatorGraph(
    ctx: *engine.SystemContext,
    svc: *AnimationService,
    rt: *AnimationService.AnimatorRuntime,
    anim: *assets_mod.Animator,
    controller: *const assets_mod.AnimationControllerAsset,
    transition_contexts: *const [assets_mod.Animator.MAX_LAYERS]?graph_instance_mod.GraphInstance.TransitionContext,
    handle: GraphHandle,
    entity: engine.EntityHandle,
    dt: f32,
) !void {
    const graph_instance = try svc.graphForAnimator(handle, entity);
    for (anim.layers, 0..) |layer, index| {
        _ = graph_instance.setRuntimeMask(index, if (index < anim.layer_count) layer.mask else null);
    }
    try updateAnimatorGraphState(graph_instance, anim, controller, transition_contexts);
    // The graph combines the loop-aware deltas of its clip samplers by its own weights, so its delta is
    // used directly instead of differencing the final root pose (which would jump back at each wrap).
    const root_index: ?usize = if (anim.root_bone_target != 0) rt.binding.target_map.get(anim.root_bone_target) else null;
    graph_instance.root_motion_target = if (root_index != null) anim.root_bone_target else null;
    try evaluateRegisteredGraph(graph_instance, &rt.pose_buffer, &rt.blend_pose_a, dt);
    try drainGraphEvents(ctx, graph_instance, entity);
    if (root_index) |root| {
        const rest = rt.pose_buffer.rest_poses[root];
        const graph_delta = graph_instance.root_motion;
        for (0..3) |axis| anim.root_motion.translation[axis] += graph_delta.translation[axis];
        anim.root_motion.rotation = pose_mod.normalizeQuat(pose_mod.quatMul(
            graph_delta.rotation,
            anim.root_motion.rotation,
        ));
        root_motion_mod.RootMotionExtractor.zeroVisualRoot(&rt.pose_buffer.poses[root], rest);
    }
}

/// Supplies the existing controller state selected by its conditions to any graph Animator-state adapter nodes.
fn updateAnimatorGraphState(
    instance: *graph_instance_mod.GraphInstance,
    animator: *const assets_mod.Animator,
    controller: *const assets_mod.AnimationControllerAsset,
    transition_contexts: *const [assets_mod.Animator.MAX_LAYERS]?graph_instance_mod.GraphInstance.TransitionContext,
) !void {
    for (instance.plan.steps) |step| {
        if (!std.mem.eql(u8, step.type_id, graph_builtins.ANIMATOR_STATE_ID)) continue;
        const layer_param = paramValue(step.param_names, step.params, "layer") orelse return error.InvalidAnimatorGraphState;
        const layer_value = switch (layer_param) {
            .scalar => |value| value,
            else => return error.InvalidAnimatorGraphState,
        };
        if (!std.math.isFinite(layer_value) or layer_value < 0 or layer_value > 3 or @trunc(layer_value) != layer_value) {
            return error.InvalidAnimatorGraphState;
        }
        const layer_index: usize = @intFromFloat(layer_value);
        if (layer_index >= animator.layer_count or layer_index >= controller.state_machines.len) return error.InvalidAnimatorGraphState;

        const sm = &controller.state_machines[layer_index];
        const current_state = animator.layers[layer_index].state_machine.current_state;
        var state_index: ?usize = null;
        for (sm.states, 0..) |state, index| {
            if (state.id == current_state) {
                state_index = index;
                break;
            }
        }
        const selected = state_index orelse return error.InvalidAnimatorGraphState;
        if (selected >= 7) return error.GraphStateCapacityExceeded;
        _ = instance.observeAnimatorStateWithContext(@intCast(layer_index), current_state, transition_contexts[layer_index]);
        try instance.setParam(step.node_name, "state_index", .{ .scalar = @floatFromInt(selected) });
    }
}

fn drainGraphEvents(
    ctx: *engine.SystemContext,
    instance: *graph_instance_mod.GraphInstance,
    entity: engine.EntityHandle,
) !void {
    while (instance.popEvent()) |event| switch (event) {
        .state_transition => |transition| {
            const payload = GraphStateTransitionEventPayload{
                .animator = entity,
                .layer = transition.layer,
                .from_state = transition.from_state,
                .to_state = transition.to_state,
                .has_transition = transition.transition != null,
                .transition_index = if (transition.transition) |details| details.index else std.math.maxInt(u32),
                .transition_duration_s = if (transition.transition) |details| details.duration_s else 0,
                .transition_mode = if (transition.transition) |details| details.mode else .crossfade,
            };
            try ctx.events.post(.{
                .name = "animation.graph_state_transition",
                .payload = std.mem.asBytes(&payload),
                .entity_handle = @bitCast(entity),
            });
        },
        .clip_marker => |marker| {
            const fallback = GraphClipMarkerEventPayload{
                .animator = entity,
                .node_hash = marker.node_hash,
                .clip_hash = marker.clip_hash,
                .time_s = marker.time_s,
            };
            try ctx.events.post(.{
                .name = if (marker.name_len > 0) marker.name[0..marker.name_len] else "animation.graph_event",
                .payload = if (marker.payload_len > 0)
                    marker.payload[0..marker.payload_len]
                else
                    std.mem.asBytes(&fallback),
                .entity_handle = @bitCast(entity),
            });
        },
        .graph_signal => |signal| {
            const payload = GraphSignalEventPayload{
                .animator = entity,
                .event_id = signal.event_id,
                .time_s = signal.time_s,
                .node_hash = signal.node_hash,
            };
            try ctx.events.post(.{
                .name = "animation.graph_signal",
                .payload = std.mem.asBytes(&payload),
                .entity_handle = @bitCast(entity),
            });
        },
    };
}

fn paramValue(names: []const []const u8, values: []const @import("graph/graph.zig").ParamValue, wanted: []const u8) ?@import("graph/graph.zig").ParamValue {
    for (names, values) |name, value| {
        if (std.mem.eql(u8, name, wanted)) return value;
    }
    return null;
}

/// Evaluates a registered skeleton graph over the just-composed controller pose and replaces the pose atomically.
fn evaluateRegisteredGraph(
    instance: *graph_instance_mod.GraphInstance,
    pose: *pose_mod.PoseBuffer,
    scratch: *pose_mod.PoseBuffer,
    dt: f32,
) !void {
    if (instance.plan.output_type != .skeleton_pose) return error.GraphOutputTypeMismatch;
    if (scratch.bone_count != pose.bone_count) return error.GraphPoseSizeMismatch;
    const value = try instance.evaluateWithPose(dt, pose);
    const graph_pose = switch (value) {
        .skeleton_pose => |poses| poses,
        else => return error.GraphOutputTypeMismatch,
    };
    if (graph_pose.len != pose.bone_count) return error.GraphPoseSizeMismatch;

    scratch.copyFrom(pose) catch unreachable;
    for (graph_pose, 0..) |bone_pose, index| scratch.setPose(index, bone_pose);
    pose.copyFrom(scratch) catch unreachable;
}

fn computeAndUpdateGlobal(world: *engine.World, entity: engine.EntityHandle, depth: usize) ?[16]f32 {
    if (depth >= 64 or !world.isAlive(entity)) return null;
    const local = world.getConst(entity, LocalTransform3D) orelse {
        if (world.getConst(entity, GlobalTransform3D)) |g| return g.m;
        return null;
    };
    const lm = scene.incremental.trs4(local.*);
    if (scene.graph.parentView(world, entity)) |p| {
        if (computeAndUpdateGlobal(world, p.entity, depth + 1)) |pm| {
            const m = scene.incremental.mul4(pm, lm);
            if (world.get(entity, GlobalTransform3D)) |g| g.m = m;
            return m;
        }
    }
    if (world.get(entity, GlobalTransform3D)) |g| g.m = lm;
    return lm;
}

/// Propagates `GlobalTransform3D` in persistent topological order (`topo_order`, parents before children)
/// for all active `Animator` skeletons.
pub fn propagateSkeletonGlobals(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(AnimationService) orelse return;
    var aq = try ctx.query(.{
        .read = .{assets_mod.Animator},
    });
    defer aq.deinit();

    while (aq.next()) |arow| {
        const anim = arow.read(assets_mod.Animator);
        if (!anim.enabled) continue;
        if (svc.getController(anim.controller_id) == null) continue;
        const rt = svc.getAnimatorRuntime(arow.entity) orelse continue;

        for (rt.binding.topo_order.items) |bone_idx| {
            const bone_ent = rt.binding.entities.items[bone_idx];
            if (!ctx.world.isAlive(bone_ent)) continue;
            const lxf = ctx.world.getConst(bone_ent, LocalTransform3D) orelse continue;
            const lm = scene.incremental.trs4(lxf.*);
            const global_m = if (scene.graph.parentView(ctx.world, bone_ent)) |p| blk: {
                if (ctx.world.isAlive(p.entity)) {
                    const parent_is_same_rig = if (ctx.world.getConst(p.entity, player_mod.AnimationTarget)) |pt|
                        std.meta.eql(pt.player, arow.entity)
                    else
                        false;
                    if (parent_is_same_rig) {
                        if (ctx.world.getConst(p.entity, GlobalTransform3D)) |pg| {
                            break :blk scene.incremental.mul4(pg.m, lm);
                        }
                    } else if (computeAndUpdateGlobal(ctx.world, p.entity, 0)) |pm| {
                        break :blk scene.incremental.mul4(pm, lm);
                    }
                }
                break :blk lm;
            } else lm;
            if (ctx.world.get(bone_ent, GlobalTransform3D)) |g| {
                g.m = global_m;
            }
        }
    }
}

/// Applies evaluated `Animator` `PoseBuffer`s onto `AnimationTarget` entities' `LocalTransform3D`
/// and propagates `GlobalTransform3D` in topological order so downstream IK and attachment systems
/// observe current-frame transforms regardless of ECS entity spawn or query order.
pub fn animatorApplySystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(AnimationService) orelse return;

    // Pass 1: Write all LocalTransform3D values.
    var q = try ctx.query(.{
        .read = .{player_mod.AnimationTarget},
        .write = .{LocalTransform3D},
    });
    defer q.deinit();

    // Bones of one rig are usually adjacent, so the previous row's Animator and runtime lookups are reused.
    // Nothing is inserted or removed while the query runs, so the cached runtime pointer stays valid.
    var cached_owner: ?engine.EntityHandle = null;
    var cached_rt: ?*const AnimationService.AnimatorRuntime = null;
    while (q.next()) |row| {
        const target = row.read(player_mod.AnimationTarget);
        if (cached_owner == null or !std.meta.eql(cached_owner.?, target.player)) {
            cached_owner = target.player;
            cached_rt = blk: {
                const anim = ctx.world.getConst(target.player, assets_mod.Animator) orelse break :blk null;
                if (!anim.enabled) break :blk null;
                if (svc.getController(anim.controller_id) == null) break :blk null;
                break :blk svc.getAnimatorRuntime(target.player);
            };
        }
        const rt = cached_rt orelse continue;
        const bone_idx = rt.binding.findBone(target.id) orelse continue;
        const bp = rt.pose_buffer.getPose(bone_idx);
        const lxf = row.write(LocalTransform3D);
        lxf.translation = bp.translation;
        lxf.rotation = bp.rotation;
        lxf.scale = bp.scale;
    }

    // Pass 2: Propagate GlobalTransform3D in persistent topological order.
    try propagateSkeletonGlobals(ctx);
}

test "syncRuntimeBones detects parent hierarchy changes" {
    const alloc = std.testing.allocator;
    var world = engine.World.init(alloc);
    defer world.deinit();

    const bone_a = try world.spawn();
    const bone_b = try world.spawn();
    try scene.graph.reparent(&world, bone_b, bone_a, .{});

    var rt = AnimationService.AnimatorRuntime.init(alloc);
    defer rt.deinit();

    const targets = [_]TargetGatherEntry{
        .{ .entity = bone_a, .target_id = 1, .rest_pose = pose_mod.BonePose.identity },
        .{ .entity = bone_b, .target_id = 2, .rest_pose = pose_mod.BonePose.identity },
    };

    try syncRuntimeBones(&world, alloc, &rt, &targets);
    try std.testing.expectEqual(@as(usize, 2), rt.binding.topo_order.items.len);
    // bone_a (idx 0) must precede bone_b (idx 1)
    try std.testing.expectEqual(@as(usize, 0), rt.binding.topo_order.items[0]);
    try std.testing.expectEqual(@as(usize, 1), rt.binding.topo_order.items[1]);

    // Reparent: bone_a is now child of bone_b
    try scene.graph.reparent(&world, bone_b, null, .{});
    try scene.graph.reparent(&world, bone_a, bone_b, .{});

    try syncRuntimeBones(&world, alloc, &rt, &targets);
    // bone_b (idx 1) must now precede bone_a (idx 0)
    try std.testing.expectEqual(@as(usize, 1), rt.binding.topo_order.items[0]);
    try std.testing.expectEqual(@as(usize, 0), rt.binding.topo_order.items[1]);
}

test "parsed .animctrl clip names resolve via AnimationService" {
    const alloc = std.testing.allocator;
    var svc = AnimationService.init(alloc);
    defer svc.deinit();

    const walk_clip = try clip_mod.AnimationClip.init(alloc, 1.0, "anim://walk");
    const walk_id = try svc.registerClip(walk_clip);
    const run_clip = try clip_mod.AnimationClip.init(alloc, 0.8, "anim://run");
    const run_id = try svc.registerClip(run_clip);

    const json_src =
        \\{
        \\  "name": "locomotion",
        \\  "blend_spaces_1d": [
        \\    {
        \\      "id": 1,
        \\      "samples": [
        \\        { "position": 0.0, "clip_uri": "anim://walk" },
        \\        { "position": 1.0, "clip_id": "anim://run" }
        \\      ]
        \\    }
        \\  ],
        \\  "state_machines": [
        \\    {
        \\      "initial_state_id": 1,
        \\      "states": [
        \\        { "id": 1, "name": "Walk", "clip_uri": "anim://walk" },
        \\        { "id": 2, "name": "Run", "clip_id": "anim://run" }
        \\      ]
        \\    }
        \\  ]
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const parsed = try parseAnimCtrlJson(arena.allocator(), json_src);
    try resolvePendingClips(&svc, parsed.pending_clips);
    const asset = parsed.asset;
    try std.testing.expectEqual(walk_id, asset.blend_spaces_1d[0].samples[0].clip_id);
    try std.testing.expectEqual(run_id, asset.blend_spaces_1d[0].samples[1].clip_id);
    try std.testing.expectEqual(walk_id, asset.state_machines[0].states[0].kind.clip);
    try std.testing.expectEqual(run_id, asset.state_machines[0].states[1].kind.clip);
}

test "model clip roles honor model scope and preferred aliases" {
    var service = AnimationService.init(std.testing.allocator);
    defer service.deinit();
    const walk = try service.registerClip(try clip_mod.AnimationClip.init(std.testing.allocator, 2, "Walk"));
    const jog = try service.registerClip(try clip_mod.AnimationClip.init(std.testing.allocator, 1, "Jog"));
    try std.testing.expectEqual(jog, service.resolveModelClip(&.{ walk, jog }, &.{ "jog", "walk" }).?);
    try std.testing.expect(service.resolveModelClip(&.{walk}, &.{"Jog"}) == null);
    try std.testing.expectEqual(@as(f32, 2), service.clipInfo(walk).?.duration_s);
}
