//! Stage 10 Render Extension Hooks & Quality Presets (`src/renderer/prism/core/extensions.zig`).
//!
//! Provides versioned third-party render pass extension points (`before_opaque`,
//! `after_opaque`, `before_tonemap`, `after_tonemap`) with scoped owner revocation,
//! plus the canonical Prism quality preset matrix (`low`, `medium`, `high`, `ultra`).

const std = @import("std");
const types = @import("types.zig");
const render_graph = @import("render_graph.zig");
const graphics = @import("graphics");

const gpu = graphics.gpu;

/// Ordered hook points where external packages can inject custom render work.
pub const RenderHookPoint = enum(u8) {
    before_opaque = 0,
    after_opaque = 1,
    before_tonemap = 2,
    after_tonemap = 3,
};

/// A resource the renderer exposes at a plugin hook point.
pub const ExtensionResource = enum(u8) { scene_color, depth, frame_color };

/// Access a plugin hook declares for a renderer-owned resource.
pub const ResourceAccessMode = enum(u8) { read, write, read_write };

/// Trusted extension metadata validated before a hook runs.
///
/// This declaration checks that requested resources are available and allowed at the hook point.
/// It is not a sandbox: callbacks also receive the low-level frame recorder and must obey the
/// declared access contract themselves.
pub const ExtensionResourceAccess = struct {
    resource: ExtensionResource,
    mode: ResourceAccessMode,
};

/// Frame and attachment access supplied while PBR records the real GPU command stream.
pub const RenderExtensionContext = struct {
    point: RenderHookPoint,
    view_id: types.RenderViewId,
    frame_epoch: u64,
    frame: *graphics.frame.FrameInput,
    /// Current HDR scene attachment at scene hook points; absent after tonemapping.
    scene_color: ?gpu.TextureViewHandle = null,
    /// Current depth attachment where PBR has made it available.
    depth: ?gpu.TextureViewHandle = null,
};

/// Callback invoked at a real PBR command-recording hook point.
pub const RenderHookFn = *const fn (ctx: ?*anyopaque, frame: *RenderExtensionContext) anyerror!void;

/// Descriptor for a third-party render extension hook.
pub const RenderExtensionHook = struct {
    id: []const u8,
    owner_id: u64,
    point: RenderHookPoint,
    priority: i32 = 0,
    accesses: []const ExtensionResourceAccess = &.{},
    ctx: ?*anyopaque = null,
    execute: RenderHookFn,
};

/// Errors returned by `ExtensionRegistry.registerPass`.
pub const ExtensionPassError = render_graph.RenderGraphError || error{PassGraphNotAttached};

/// Counts returned by `ExtensionRegistry.unloadOwner`.
pub const ExtensionUnloadReport = struct {
    /// Render hooks removed for the owner.
    hooks: usize = 0,
    /// Passes, extractors and resources removed from the attached pass graph.
    passes: render_graph.UnloadReport = .{},
};

/// Counts returned by `ExtensionRegistry.teardownOwner`.
pub const ExtensionTeardownReport = struct {
    /// Render hooks removed for the owner.
    hooks: usize = 0,
    /// Removals and orphans of the attached pass graph. Empty when no graph is attached.
    passes: render_graph.TeardownReport = .{},
};

/// Registry managing versioned third-party render hooks with deterministic ordering and owner revocation. It is also
/// the owner of extension passes: `registerPass` and `unloadOwner` route to the pass graph attached with `attachPasses`,
/// so one registry revokes everything an owner contributed.
pub const ExtensionRegistry = struct {
    allocator: std.mem.Allocator,
    hooks: std.ArrayList(RenderExtensionHook),
    /// Pass graph that receives the extension passes. Borrowed: the attaching owner keeps it alive until `attachPasses`
    /// is called again with another graph or the registry is destroyed. Null until attached.
    passes: ?*render_graph.RenderGraph = null,

    /// Initializes an empty `ExtensionRegistry` with no pass graph attached.
    pub fn init(allocator: std.mem.Allocator) ExtensionRegistry {
        return .{
            .allocator = allocator,
            .hooks = .empty,
        };
    }

    /// Routes `registerPass` and `unloadOwner` to `graph`. The graph must outlive this registry. Never fails.
    pub fn attachPasses(self: *ExtensionRegistry, graph: *render_graph.RenderGraph) void {
        self.passes = graph;
    }

    /// Registers a pass of an extension in the attached graph, with the owner in `desc.owner_id`. The graph validates the
    /// pass exactly as `RenderGraph.registerPass` does. Errors: `InvalidOwner` for owner 0 (the host registers its passes
    /// on the graph directly), `PassGraphNotAttached`, and every error of `RenderGraph.registerPass`. On error the graph
    /// is unchanged.
    pub fn registerPass(self: *ExtensionRegistry, desc: render_graph.PassDescriptor) ExtensionPassError!void {
        if (desc.owner_id == 0) return error.InvalidOwner;
        const graph = self.passes orelse return error.PassGraphNotAttached;
        try graph.registerPass(desc);
    }

    /// Removes every pass, extractor and resource of `owner_id` from the attached graph, then every render hook of that
    /// owner. Refused with `OwnerInUse` when another pass depends on them; then nothing is removed. Errors: `InvalidOwner`
    /// for owner 0, `OwnerInUse`, `OutOfMemory`.
    pub fn unloadOwner(self: *ExtensionRegistry, owner_id: u64) ExtensionPassError!ExtensionUnloadReport {
        if (owner_id == 0) return error.InvalidOwner;
        var report = ExtensionUnloadReport{};
        if (self.passes) |graph| report.passes = try graph.unloadOwner(owner_id);
        report.hooks = self.unregisterByOwner(owner_id);
        return report;
    }

    /// Tears down everything `owner_id` contributed: its render hooks, and its passes and extractors in the attached graph.
    /// It never refuses. A pass or extractor that another node still needs is kept as an orphan and reported in the
    /// result; see `RenderGraph.teardownOwner`. Hooks are removed first. If the graph teardown fails, the owner's graph
    /// nodes are marked orphaned, so that no callback of the owner runs again, and the error is returned. Errors:
    /// `InvalidOwner` for owner 0, `OutOfMemory`. Calling it again for the same owner changes nothing.
    pub fn teardownOwner(self: *ExtensionRegistry, owner_id: u64) ExtensionPassError!ExtensionTeardownReport {
        if (owner_id == 0) return error.InvalidOwner;
        var report = ExtensionTeardownReport{};
        report.hooks = self.unregisterByOwner(owner_id);
        const graph = self.passes orelse return report;
        report.passes = graph.teardownOwner(owner_id) catch |err| {
            graph.orphanOwner(owner_id);
            return err;
        };
        return report;
    }

    /// Releases owned hook ID copies and storage.
    pub fn deinit(self: *ExtensionRegistry) void {
        for (self.hooks.items) |h| {
            self.allocator.free(h.id);
            if (h.accesses.len > 0) self.allocator.free(h.accesses);
        }
        self.hooks.deinit(self.allocator);
    }

    /// Registers a render extension hook. Rejects duplicate `id` with `error.DuplicateRenderHook`.
    pub fn registerHook(self: *ExtensionRegistry, hook: RenderExtensionHook) !void {
        if (hook.id.len == 0) return error.InvalidRenderHookId;
        try validateHook(hook);
        for (self.hooks.items) |existing| {
            if (std.mem.eql(u8, existing.id, hook.id)) return error.DuplicateRenderHook;
        }
        const id_copy = try self.allocator.dupe(u8, hook.id);
        errdefer self.allocator.free(id_copy);
        const accesses_copy = try self.allocator.dupe(ExtensionResourceAccess, hook.accesses);
        errdefer self.allocator.free(accesses_copy);
        var copy = hook;
        copy.id = id_copy;
        copy.accesses = accesses_copy;
        try self.hooks.append(self.allocator, copy);
        std.mem.sort(RenderExtensionHook, self.hooks.items, {}, lessThan);
    }

    /// Removes all hooks owned by `owner_id` (used on plugin unload / module stop).
    pub fn unregisterByOwner(self: *ExtensionRegistry, owner_id: u64) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.hooks.items.len) {
            if (self.hooks.items[i].owner_id == owner_id) {
                const h = self.hooks.orderedRemove(i);
                self.allocator.free(h.id);
                if (h.accesses.len > 0) self.allocator.free(h.accesses);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    /// Executes hooks registered at `context.point` in deterministic `(priority, id)` order.
    pub fn executePoint(self: *const ExtensionRegistry, context: *RenderExtensionContext) !usize {
        var ran: usize = 0;
        for (self.hooks.items) |h| {
            if (h.point != context.point) continue;
            try validateContext(h, context.*);
            try h.execute(h.ctx, context);
            ran += 1;
        }
        return ran;
    }

    fn lessThan(_: void, a: RenderExtensionHook, b: RenderExtensionHook) bool {
        if (a.point != b.point) return @backingInt(a.point) < @backingInt(b.point);
        if (a.priority != b.priority) return a.priority < b.priority;
        return std.mem.lessThan(u8, a.id, b.id);
    }

    fn validateHook(hook: RenderExtensionHook) !void {
        for (hook.accesses, 0..) |access, i| {
            for (hook.accesses[0..i]) |previous| {
                if (previous.resource == access.resource) return error.DuplicateExtensionResourceAccess;
            }
            const valid = switch (access.resource) {
                .scene_color => hook.point != .after_tonemap,
                .depth => (hook.point == .after_opaque or hook.point == .before_tonemap) and access.mode == .read,
                .frame_color => hook.point == .after_tonemap and access.mode != .read,
            };
            if (!valid) return error.InvalidExtensionResourceAccess;
        }
    }

    fn validateContext(hook: RenderExtensionHook, context: RenderExtensionContext) !void {
        for (hook.accesses) |access| switch (access.resource) {
            .scene_color => if (context.scene_color == null) return error.MissingExtensionResource,
            .depth => if (context.depth == null) return error.MissingExtensionResource,
            .frame_color => {},
        };
    }

    /// Returns total registered hook count.
    pub fn count(self: *const ExtensionRegistry) usize {
        return self.hooks.items.len;
    }
};

/// High-level Prism quality preset tier.
pub const QualityPreset = enum(u8) {
    low = 0,
    medium = 1,
    high = 2,
    ultra = 3,
};

/// Resolved feature policy for a `QualityPreset`.
pub const QualityPresetConfig = struct {
    shadow_cascades: u32,
    pcss_enabled: bool,
    ssao_enabled: bool,
    volumetric_enabled: bool,
    bloom_enabled: bool,
    anti_aliasing: types.AntiAliasingMode,
    resolution_scale: f32,
};

/// Returns the canonical Prism feature policy for `preset`.
pub fn presetConfig(preset: QualityPreset) QualityPresetConfig {
    return switch (preset) {
        .low => .{
            .shadow_cascades = 2,
            .pcss_enabled = false,
            .ssao_enabled = false,
            .volumetric_enabled = false,
            .bloom_enabled = false,
            .anti_aliasing = .fxaa,
            .resolution_scale = 0.85,
        },
        .medium => .{
            .shadow_cascades = 3,
            .pcss_enabled = false,
            .ssao_enabled = true,
            .volumetric_enabled = false,
            .bloom_enabled = true,
            .anti_aliasing = .fxaa,
            .resolution_scale = 1.0,
        },
        .high => .{
            .shadow_cascades = 4,
            .pcss_enabled = true,
            .ssao_enabled = true,
            .volumetric_enabled = true,
            .bloom_enabled = true,
            .anti_aliasing = .taa,
            .resolution_scale = 1.0,
        },
        .ultra => .{
            .shadow_cascades = 4,
            .pcss_enabled = true,
            .ssao_enabled = true,
            .volumetric_enabled = true,
            .bloom_enabled = true,
            .anti_aliasing = .taa,
            .resolution_scale = 1.0,
        },
    };
}
