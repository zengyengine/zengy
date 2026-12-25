//! Render pass graph with owner-scoped extensions (`src/renderer/prism/core/render_graph.zig`, A07.2).
//!
//! `RenderGraph` holds render resources and passes. Its extractors (A07.1) live in an `ExtractRegistry` that the graph
//! borrows. In an App that registry is `ExtractState.registry` of the `render.extract` schedule, which is the only
//! place where extraction runs. `runFrame` reads the lanes that schedule published and never extracts on its own.
//! Every mutation compiles the whole graph before it is kept: a rejected pass, extractor or unload leaves the graph
//! exactly as it was.
//!
//! Model:
//! - An extractor publishes one `extracted` resource that has the extractor's name. Extractors run before all passes.
//! - A pass names its `inputs` and `outputs` (resource names) and optionally `after` / `before` (pass names). Every
//!   name must already be registered, so validation is order-sensitive at registration time.
//!
//! Validation, applied by every mutation:
//! 1. Unknown names fail with `UnknownResource` or `UnknownPass`.
//! 2. Protected writes: passes never write `extracted` resources, and only owner 0 writes `host` resources
//!    (`ProtectedResourceWrite`).
//! 3. Writers of one resource must be ordered by `after` / `before` edges, directly or transitively. Otherwise the
//!    second writer is rejected with `DuplicateWriterWithoutOrder`. Exception: two plugin passes (nonzero owner) may
//!    write a `shared_writes` resource without an edge; they are then ordered by name and do not depend on each other.
//! 4. A read needs a producer: a writer that is not required to run after the reader. A writer that must run after
//!    the reader does not count, so a read placed before every writer fails with `ReadBeforeWrite`. A read of an
//!    `imported` resource needs no writer. Readers run after all their producers and therefore observe the last
//!    writer in compiled order.
//! 5. The combined edges must be acyclic (`CyclicPassDependency`).
//!
//! Compiled order: extractors first, then passes in dependency order. Ties are broken by name, so the order depends
//! only on the set of registered nodes and not on registration order.
//!
//! Lifecycle: `unloadOwner(owner)` removes the owner's passes, extractors and resources. It is refused with
//! `OwnerInUse` when any other owner depends on them, where dependency means a read or write of their resources, an
//! `after` / `before` edge, or a graph that would no longer validate. Owner 0 (the host) cannot be unloaded.
//! `teardownOwner(owner)` is the plugin path and never refuses. It removes what no remaining node needs, deciding the
//! nodes in reverse compiled order (dependents first). What a remaining node still needs stays as an orphan: it is kept
//! for that node, it is never executed again, and a later teardown or unload removes it once nothing refers to it.
//! `deinit` removes from the borrowed registry the extractors this graph registered, so the registry must outlive the
//! graph. Passes hold no GPU objects here, so there is no retirement step; callers that own GPU state release it after
//! the removal returns.

const std = @import("std");
const pass_graph = @import("pass_graph.zig");
const render_resources = @import("render_resources.zig");
const extract = @import("extract.zig");

/// Pass scope, shared with `pass_graph.zig`.
pub const PassScope = pass_graph.PassScope;
/// Failure policy of a pass, shared with `pass_graph.zig`.
pub const PassFailurePolicy = pass_graph.PassFailurePolicy;

/// Pass body. `ctx` is the pass's own context. `lanes` is the published extraction registry: read-only, and valid
/// only during the call.
pub const PassExecuteFn = *const fn (ctx: ?*anyopaque, lanes: *const extract.ExtractRegistry) anyerror!void;

/// Errors returned by `RenderGraph` operations. An error always leaves the graph unchanged, except that
/// `OutOfMemory` may be returned by a final refresh in `unloadOwner`. `NoPublishedFrame` is returned by `runFrame`
/// before the first frame of the extraction registry has been published.
pub const RenderGraphError = render_resources.ResourceError || extract.ExtractError || error{
    InvalidPassName,
    DuplicatePass,
    UnknownResource,
    UnknownPass,
    ProtectedResourceWrite,
    ReservedResourceKind,
    DuplicateWriterWithoutOrder,
    ReadBeforeWrite,
    CyclicPassDependency,
    InvalidOwner,
    OwnerInUse,
    NoPublishedFrame,
};

/// Declaration request for one pass.
pub const PassDescriptor = struct {
    /// Unique pass name. Must not be empty.
    name: []const u8,
    /// 0 for the host; otherwise the extension that registers the pass.
    owner_id: u64 = 0,
    /// Scope recorded for the executor; the graph does not interpret it.
    scope: PassScope = .view,
    /// Passes that must run before this one. Each must already be registered.
    after: []const []const u8 = &.{},
    /// Passes that must run after this one. Each must already be registered.
    before: []const []const u8 = &.{},
    /// Resources this pass reads.
    inputs: []const []const u8 = &.{},
    /// Resources this pass writes. Each must already be declared.
    outputs: []const []const u8 = &.{},
    /// What happens when `execute` fails during `runFrame`.
    failure: PassFailurePolicy = .abort_frame,
    /// Opaque context passed to `execute`. The graph does not free it.
    ctx: ?*anyopaque = null,
    /// Pass body.
    execute: PassExecuteFn,
};

/// One node of the compiled order.
pub const Step = struct {
    kind: Kind,
    /// Index into the extractor list (`kind == .extract`) or the pass list (`kind == .pass`) of the current state.
    index: usize,

    /// Kind of compiled node.
    pub const Kind = enum(u8) { extract, pass };
};

/// Counts returned by `unloadOwner`. A strict unload also sweeps orphans that nothing refers to any more, and their
/// removals are counted here too.
pub const UnloadReport = struct {
    passes: usize = 0,
    extractors: usize = 0,
    resources: usize = 0,
};

/// Counts returned by `teardownOwner`. The removal counts include the orphans that the same call swept.
pub const TeardownReport = struct {
    /// Passes removed from the graph.
    passes: usize = 0,
    /// Extractors removed from the borrowed registry.
    extractors: usize = 0,
    /// Resources removed from the graph.
    resources: usize = 0,
    /// Passes of the owner that a remaining node still needs. This call kept them and marked them orphaned.
    orphaned_passes: usize = 0,
    /// Extractors of the owner that a remaining pass still reads. This call kept them and marked them orphaned.
    orphaned_extractors: usize = 0,
};

/// Result of one `runFrame` call.
pub const RunReport = struct {
    /// Epoch of the published frame whose lanes the passes read.
    epoch: u64,
    /// Passes whose `execute` returned without error.
    passes_run: usize = 0,
    /// Passes skipped after a failure under `skip_pass`.
    passes_skipped: usize = 0,
    /// Passes skipped after a failure under `fallback`. The caller supplies the fallback work from the report.
    passes_fallback: usize = 0,
    /// Orphaned passes, skipped because their owner is gone. Their callbacks are never run again.
    passes_orphaned: usize = 0,
};

/// Render resources and passes with owner-scoped lifecycle and deterministic compiled order. The extractors are
/// registered in the borrowed `extracts` registry; the graph never extracts and never frees that registry.
pub const RenderGraph = struct {
    allocator: std.mem.Allocator,
    resources: render_resources.RenderResourceRegistry,
    /// Borrowed extraction registry. Owned by the caller; in an App it is `ExtractState.registry`. Must outlive the graph.
    extracts: *extract.ExtractRegistry,
    passes: std.ArrayList(PassRecord) = .empty,
    /// Compiled order of the current state. Always valid: every mutation replaces it only on success.
    order: std.ArrayList(Step) = .empty,

    /// Creates an empty graph whose extractors live in `extracts`. Every allocation of the graph uses `allocator`.
    pub fn init(allocator: std.mem.Allocator, extracts: *extract.ExtractRegistry) RenderGraph {
        return .{
            .allocator = allocator,
            .resources = render_resources.RenderResourceRegistry.init(allocator),
            .extracts = extracts,
        };
    }

    /// Releases every pass, resource and the compiled order. Removes from the borrowed registry each extractor that
    /// this graph registered, and leaves every other extractor of that registry in place.
    pub fn deinit(self: *RenderGraph) void {
        for (self.resources.records.items) |record| {
            if (record.kind == .extracted) _ = self.extracts.unregisterName(record.name);
        }
        for (self.passes.items) |*pass| pass.deinit(self.allocator);
        self.passes.deinit(self.allocator);
        self.order.deinit(self.allocator);
        self.resources.deinit();
    }

    /// Declares a resource that passes may read or write. Errors: `ReservedResourceKind` for `.extracted` (only
    /// `registerExtractor` creates those), `InvalidResourceName`, `DuplicateResource`, `OutOfMemory`. On error the
    /// graph is unchanged.
    pub fn declareResource(self: *RenderGraph, desc: render_resources.ResourceDesc) RenderGraphError!void {
        if (desc.kind == .extracted) return error.ReservedResourceKind;
        try self.resources.declare(desc);
    }

    /// Registers a pass. The graph is validated with the pass included; on any error the pass is removed again.
    /// Errors: `InvalidPassName`, `DuplicatePass`, plus every validation error listed on this module.
    pub fn registerPass(self: *RenderGraph, desc: PassDescriptor) RenderGraphError!void {
        if (desc.name.len == 0) return error.InvalidPassName;
        if (self.passIndex(desc.name, .{}) != null) return error.DuplicatePass;
        var record = try PassRecord.init(self.allocator, desc);
        self.passes.append(self.allocator, record) catch |err| {
            record.deinit(self.allocator);
            return err;
        };
        self.refreshOrder() catch |err| {
            var rejected = self.passes.pop().?;
            rejected.deinit(self.allocator);
            return err;
        };
    }

    /// Registers an extractor in the borrowed registry and declares its `extracted` output resource (same name).
    /// Extractors run before every pass, in the frame that the `render.extract` schedule publishes. On any error both the
    /// extractor and its resource are removed again. Errors: `InvalidExtractorName`, `DuplicateExtractor`,
    /// `DuplicateResource`, `OutOfMemory`.
    pub fn registerExtractor(self: *RenderGraph, desc: extract.ExtractDescriptor) RenderGraphError!void {
        if (desc.name.len == 0) return error.InvalidExtractorName;
        try self.resources.declare(.{ .name = desc.name, .owner_id = desc.owner_id, .kind = .extracted });
        errdefer _ = self.resources.removeName(desc.name);
        try self.extracts.register(desc);
        errdefer _ = self.extracts.unregisterName(desc.name);
        try self.refreshOrder();
    }

    /// Removes every pass, extractor and resource owned by `owner_id`. Refused with `OwnerInUse` (and no change) when
    /// the remaining graph would not validate without them, or when a remaining pass refers to one of their resources.
    /// Orphans of earlier teardowns that nothing refers to any more are removed as well. Errors: `InvalidOwner` for
    /// owner 0, `OwnerInUse`, `OutOfMemory` (no change).
    pub fn unloadOwner(self: *RenderGraph, owner_id: u64) RenderGraphError!UnloadReport {
        if (owner_id == 0) return error.InvalidOwner;
        var plan = try self.planRemoval(owner_id, true);
        defer plan.deinit(self.allocator);
        var report: TeardownReport = .{};
        try self.applyPlan(owner_id, &plan, &report);
        return .{ .passes = report.passes, .extractors = report.extractors, .resources = report.resources };
    }

    /// Removes what the owner's nodes contribute, as far as the rest of the graph allows, and never refuses. Nodes that
    /// no remaining node needs are removed, deciding in reverse compiled order so that a dependent goes before the node
    /// it reads. A node that a remaining node still needs (a read, an `after` / `before` edge, or a resource) is kept and
    /// marked orphaned: `runFrame` and `ExtractRegistry.extractFrame` never run it again. Orphans of earlier teardowns
    /// are removed by this call as soon as nothing refers to them. A second teardown of the same owner changes nothing.
    /// Errors: `InvalidOwner` for owner 0, `OutOfMemory`. The plan is validated before anything changes, so an error
    /// leaves the graph exactly as it was.
    pub fn teardownOwner(self: *RenderGraph, owner_id: u64) RenderGraphError!TeardownReport {
        if (owner_id == 0) return error.InvalidOwner;
        var plan = try self.planRemoval(owner_id, false);
        defer plan.deinit(self.allocator);
        var report: TeardownReport = .{};
        try self.applyPlan(owner_id, &plan, &report);
        return report;
    }

    /// Marks every pass, extractor and resource of `owner_id` as orphaned and removes nothing. This is the fallback of a
    /// teardown that failed, so that no callback of the owner runs after the failure. Never fails.
    pub fn orphanOwner(self: *RenderGraph, owner_id: u64) void {
        for (self.passes.items) |*pass| {
            if (pass.owner_id == owner_id) pass.orphaned = true;
        }
        for (self.extracts.records.items, 0..) |record, e| {
            if (record.owner_id == owner_id) self.extracts.markOrphaned(e);
        }
        for (self.resources.records.items, 0..) |record, r| {
            if (record.owner_id == owner_id) self.resources.markOrphaned(r);
        }
    }

    /// Returns true when the pass named `name` is orphaned. A missing pass is not orphaned.
    pub fn isOrphanedPass(self: *const RenderGraph, name: []const u8) bool {
        const index = self.passIndex(name, .{}) orelse return false;
        return self.passes.items[index].orphaned;
    }

    /// Returns the compiled order of the current state. The slice is valid until the next mutation. Extractor steps
    /// index the borrowed registry as it was at the last graph mutation.
    pub fn compiled(self: *const RenderGraph) []const Step {
        return self.order.items;
    }

    /// Returns the name of the extractor or pass a step refers to.
    pub fn stepName(self: *const RenderGraph, step: Step) []const u8 {
        return switch (step.kind) {
            .extract => self.extracts.records.items[step.index].name,
            .pass => self.passes.items[step.index].name,
        };
    }

    /// Returns the number of registered passes.
    pub fn passCount(self: *const RenderGraph) usize {
        return self.passes.items.len;
    }

    /// Runs the passes of one frame in compiled order against the lanes that the extraction registry published last.
    /// Extraction does not happen here: the `render.extract` schedule (or its test stand-in, a direct
    /// `ExtractRegistry.extractFrame`) publishes the frame first. A pass failure follows the pass's policy:
    /// `abort_frame` returns the error, while `skip_pass` and `fallback` count the pass and continue.
    /// Errors: `NoPublishedFrame` before the first publication, and `abort_frame` pass errors as returned by the callbacks.
    pub fn runFrame(self: *RenderGraph) anyerror!RunReport {
        if (self.extracts.published_epoch == 0) return error.NoPublishedFrame;
        var report = RunReport{ .epoch = self.extracts.published_epoch };
        for (self.order.items) |step| {
            if (step.kind != .pass) continue;
            const pass = &self.passes.items[step.index];
            // The owner is gone: its callback and context must not be used again.
            if (pass.orphaned) {
                report.passes_orphaned += 1;
                continue;
            }
            pass.execute(pass.ctx, self.extracts) catch |err| switch (pass.failure) {
                .abort_frame => return err,
                .skip_pass => {
                    report.passes_skipped += 1;
                    continue;
                },
                .fallback => {
                    report.passes_fallback += 1;
                    continue;
                },
            };
            report.passes_run += 1;
        }
        return report;
    }

    fn refreshOrder(self: *RenderGraph) RenderGraphError!void {
        var next: std.ArrayList(Step) = .empty;
        errdefer next.deinit(self.allocator);
        try self.compileInto(.{}, &next);
        self.order.deinit(self.allocator);
        self.order = next;
    }

    /// Validates the graph with the `hidden` nodes removed and writes its compiled order to `out`. `out` must be empty.
    /// It is written only when the graph validates. Errors: the validation errors of this module and `OutOfMemory`.
    fn compileInto(self: *const RenderGraph, hidden: Hidden, out: *std.ArrayList(Step)) RenderGraphError!void {
        const alloc = self.allocator;
        const ext_count = self.extracts.count();
        const pass_count = self.passes.items.len;
        const n = ext_count + pass_count;

        // Node ids: extractors 0..ext_count, then passes. Hidden nodes have no edges and are skipped below.
        const visible = try alloc.alloc(bool, n);
        defer alloc.free(visible);
        for (0..ext_count) |e| visible[e] = !hidden.hidesExtract(e);
        for (0..pass_count) |p| visible[ext_count + p] = !hidden.hidesPass(p);

        const edge = try alloc.alloc(bool, n * n);
        defer alloc.free(edge);
        @memset(edge, false);

        // Every extractor runs before every pass.
        for (0..ext_count) |e| {
            if (!visible[e]) continue;
            for (0..pass_count) |p| {
                if (visible[ext_count + p]) edge[e * n + ext_count + p] = true;
            }
        }

        for (self.passes.items, 0..) |pass, p| {
            if (!visible[ext_count + p]) continue;
            const me = ext_count + p;
            for (pass.after) |name| {
                const q = self.passIndex(name, hidden) orelse return error.UnknownPass;
                if (q == p) return error.CyclicPassDependency;
                edge[(ext_count + q) * n + me] = true;
            }
            for (pass.before) |name| {
                const q = self.passIndex(name, hidden) orelse return error.UnknownPass;
                if (q == p) return error.CyclicPassDependency;
                edge[me * n + ext_count + q] = true;
            }
            for (pass.inputs) |name| {
                _ = self.visibleResource(name, hidden) orelse return error.UnknownResource;
            }
            for (pass.outputs) |name| {
                const resource = self.visibleResource(name, hidden) orelse return error.UnknownResource;
                if (resource.kind == .extracted) return error.ProtectedResourceWrite;
                if (resource.kind == .host and pass.owner_id != 0) return error.ProtectedResourceWrite;
            }
        }

        // Transitive closure of the explicit edges: `reach[a * n + b]` means a must run before b.
        const reach = try alloc.dupe(bool, edge);
        defer alloc.free(reach);
        for (0..n) |k| {
            for (0..n) |i| {
                if (!reach[i * n + k]) continue;
                for (0..n) |j| {
                    if (reach[k * n + j]) reach[i * n + j] = true;
                }
            }
        }

        // Writers of one resource must be ordered against each other.
        for (self.passes.items, 0..) |pass, p| {
            if (!visible[ext_count + p]) continue;
            for (pass.outputs) |name| {
                for (self.passes.items, 0..) |other, q| {
                    if (q == p or !visible[ext_count + q] or !containsName(other.outputs, name)) continue;
                    const a = ext_count + p;
                    const b = ext_count + q;
                    if (reach[a * n + b] or reach[b * n + a]) continue;
                    if (self.accumulates(name, pass, other)) continue;
                    return error.DuplicateWriterWithoutOrder;
                }
            }
        }

        // Each read needs a producer that is not forced to run after the reader. Producers become edges.
        const final = try alloc.dupe(bool, edge);
        defer alloc.free(final);
        for (self.passes.items, 0..) |pass, p| {
            if (!visible[ext_count + p]) continue;
            const me = ext_count + p;
            for (pass.inputs) |name| {
                const resource = self.visibleResource(name, hidden) orelse return error.UnknownResource;
                var producers: usize = 0;
                // The extractor of an `extracted` resource is a producer; its edge is already in `edge`.
                if (resource.kind == .extracted) producers += 1;
                for (self.passes.items, 0..) |writer, w| {
                    const wn = ext_count + w;
                    if (w == p or !visible[wn] or !containsName(writer.outputs, name)) continue;
                    if (reach[me * n + wn]) continue;
                    // Unordered co-writers of an accumulating target must not become each other's producers.
                    if (!reach[wn * n + me] and containsName(pass.outputs, name) and self.accumulates(name, pass, writer)) {
                        producers += 1;
                        continue;
                    }
                    final[wn * n + me] = true;
                    producers += 1;
                }
                if (producers == 0 and !resource.imported) return error.ReadBeforeWrite;
            }
        }

        // Deterministic Kahn sort: among ready nodes, pick the smallest (kind, name).
        const indegree = try alloc.alloc(usize, n);
        defer alloc.free(indegree);
        @memset(indegree, 0);
        const done = try alloc.alloc(bool, n);
        defer alloc.free(done);
        @memset(done, false);
        var remaining: usize = 0;
        for (0..n) |i| {
            if (!visible[i]) continue;
            remaining += 1;
            for (0..n) |j| {
                if (visible[j] and final[i * n + j]) indegree[j] += 1;
            }
        }
        while (remaining > 0) {
            var pick: ?usize = null;
            for (0..n) |i| {
                if (!visible[i] or done[i] or indegree[i] != 0) continue;
                if (pick == null or self.nodeBefore(i, pick.?)) pick = i;
            }
            const node = pick orelse return error.CyclicPassDependency;
            done[node] = true;
            remaining -= 1;
            const step: Step = if (node < ext_count)
                .{ .kind = .extract, .index = node }
            else
                .{ .kind = .pass, .index = node - ext_count };
            try out.append(alloc, step);
            for (0..n) |j| {
                if (visible[j] and final[node * n + j]) indegree[j] -= 1;
            }
        }
    }

    fn accumulates(self: *const RenderGraph, name: []const u8, a: PassRecord, b: PassRecord) bool {
        const resource = self.resources.find(name) orelse return false;
        return resource.shared_writes and a.owner_id != 0 and b.owner_id != 0;
    }

    /// Returns true when the pass named `name` belongs to the host (owner 0).
    pub fn passIsHost(self: *const RenderGraph, name: []const u8) bool {
        const index = self.passIndex(name, .{}) orelse return false;
        return self.passes.items[index].owner_id == 0;
    }

    /// Returns true when the pass `name` is missing or belongs to an owner that was torn down.
    pub fn passIsOrphaned(self: *const RenderGraph, name: []const u8) bool {
        for (self.passes.items) |pass| {
            if (!pass.orphaned and std.mem.eql(u8, pass.name, name)) return false;
        }
        return true;
    }

    /// Returns true when the pass at index `a` is compiled ahead of the pass at index `b`.
    pub fn runsBefore(self: *const RenderGraph, a: usize, b: usize) bool {
        for (self.order.items) |step| {
            if (step.kind != .pass) continue;
            if (step.index == a) return true;
            if (step.index == b) return false;
        }
        return false;
    }

    fn nodeBefore(self: *const RenderGraph, a: usize, b: usize) bool {
        const ext_count = self.extracts.count();
        const a_is_extract = a < ext_count;
        const b_is_extract = b < ext_count;
        if (a_is_extract != b_is_extract) return a_is_extract;
        const a_name = if (a_is_extract) self.extracts.records.items[a].name else self.passes.items[a - ext_count].name;
        const b_name = if (b_is_extract) self.extracts.records.items[b].name else self.passes.items[b - ext_count].name;
        return std.mem.lessThan(u8, a_name, b_name);
    }

    fn passIndex(self: *const RenderGraph, name: []const u8, hidden: Hidden) ?usize {
        for (self.passes.items, 0..) |pass, i| {
            if (hidden.hidesPass(i)) continue;
            if (std.mem.eql(u8, pass.name, name)) return i;
        }
        return null;
    }

    /// Returns the record of `name` unless it is an extracted resource whose extractor is hidden. Declared resources stay
    /// visible: a plan removes them only once no remaining pass refers to them.
    fn visibleResource(self: *const RenderGraph, name: []const u8, hidden: Hidden) ?*const render_resources.ResourceRecord {
        const resource = self.resources.find(name) orelse return null;
        if (resource.kind == .extracted) {
            if (self.extracts.indexOf(name)) |e| {
                if (hidden.hidesExtract(e)) return null;
            }
        }
        return resource;
    }

    /// Returns true when the graph validates with `hidden` removed. `OutOfMemory` is an error; every validation error
    /// means that the removal is not possible, and is reported as false.
    fn validates(self: *const RenderGraph, hidden: Hidden) RenderGraphError!bool {
        var scratch: std.ArrayList(Step) = .empty;
        defer scratch.deinit(self.allocator);
        self.compileInto(hidden, &scratch) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        return true;
    }

    /// Returns true when a pass that the plan keeps reads or writes the resource `name`.
    fn referencedByRemaining(self: *const RenderGraph, name: []const u8, plan: *const Plan) bool {
        for (self.passes.items, 0..) |pass, p| {
            if (plan.passes[p]) continue;
            if (containsName(pass.inputs, name) or containsName(pass.outputs, name)) return true;
        }
        return false;
    }

    /// Chooses what one removal takes out, and validates it. A strict plan (unload) must take every node of `owner_id`
    /// and fails with `OwnerInUse` otherwise. Then it sweeps the orphans that nothing refers to any more. A lenient plan
    /// (teardown) selects the owner's nodes and every orphan, and keeps what the rest needs. Errors: `OwnerInUse` (strict
    /// only), `OutOfMemory`. The returned plan is owned by the caller.
    fn planRemoval(self: *const RenderGraph, owner_id: u64, strict: bool) RenderGraphError!Plan {
        var plan = try Plan.init(self.allocator, self.passes.items.len, self.extracts.count(), self.resources.records.items.len);
        errdefer plan.deinit(self.allocator);
        if (strict) {
            try self.selectRemovals(.{ .owner = owner_id, .orphans = false }, true, &plan);
            try self.selectRemovals(.{ .owner = null, .orphans = true }, false, &plan);
            // A declared resource of the owner that a remaining pass still uses would be left dangling.
            for (self.resources.records.items) |record| {
                if (record.kind == .extracted or record.owner_id != owner_id) continue;
                if (self.referencedByRemaining(record.name, &plan)) return error.OwnerInUse;
            }
        } else {
            try self.selectRemovals(.{ .owner = owner_id, .orphans = true }, false, &plan);
        }
        self.planResources(owner_id, &plan);
        return plan;
    }

    /// Adds the nodes that `sel` selects to `plan`, such that the graph still validates. The base of `plan` must already
    /// validate. A strict selection is taken all together or fails with `OwnerInUse`. A lenient selection first tries all
    /// of its nodes together, which succeeds once nothing else needs them. Otherwise each node is tried alone in reverse
    /// compiled order, so a dependent is decided before the node it reads; a node whose removal breaks validation is
    /// kept. Errors: `OwnerInUse` (strict only), `OutOfMemory`.
    fn selectRemovals(self: *const RenderGraph, sel: Selector, strict: bool, plan: *Plan) RenderGraphError!void {
        const all_passes = try self.allocator.alloc(bool, plan.passes.len);
        defer self.allocator.free(all_passes);
        const all_extracts = try self.allocator.alloc(bool, plan.extracts.len);
        defer self.allocator.free(all_extracts);
        for (self.passes.items, 0..) |pass, p| all_passes[p] = plan.passes[p] or sel.selects(pass.owner_id, pass.orphaned);
        for (self.extracts.records.items, 0..) |record, e| {
            all_extracts[e] = plan.extracts[e] or sel.selects(record.owner_id, record.orphaned);
        }
        const all_removed = try self.validates(.{ .passes = all_passes, .extracts = all_extracts });
        if (all_removed) {
            @memcpy(plan.passes, all_passes);
            @memcpy(plan.extracts, all_extracts);
            return;
        }
        if (strict) return error.OwnerInUse;

        var index = self.order.items.len;
        while (index > 0) {
            index -= 1;
            const step = self.order.items[index];
            switch (step.kind) {
                .extract => {
                    const record = self.extracts.records.items[step.index];
                    if (plan.extracts[step.index] or !sel.selects(record.owner_id, record.orphaned)) continue;
                    plan.extracts[step.index] = true;
                    if (!try self.validates(plan.hidden())) plan.extracts[step.index] = false;
                },
                .pass => {
                    const pass = self.passes.items[step.index];
                    if (plan.passes[step.index] or !sel.selects(pass.owner_id, pass.orphaned)) continue;
                    plan.passes[step.index] = true;
                    if (!try self.validates(plan.hidden())) plan.passes[step.index] = false;
                },
            }
        }
    }

    /// Decides the resources of `plan`. An extracted resource goes with its extractor. A declared resource goes once no
    /// remaining pass refers to it, and only when its owner is the one being torn down or it is already orphaned.
    /// Resources that a teardown keeps for its owner are marked orphaned when the plan is applied.
    fn planResources(self: *const RenderGraph, owner_id: u64, plan: *Plan) void {
        for (self.resources.records.items, 0..) |record, r| {
            if (record.kind == .extracted) {
                if (self.extracts.indexOf(record.name)) |e| {
                    plan.resources[r] = plan.extracts[e];
                    continue;
                }
            }
            const unused = !self.referencedByRemaining(record.name, plan);
            plan.resources[r] = unused and (record.owner_id == owner_id or record.orphaned);
        }
    }

    /// Applies a validated plan. Everything that can fail (the compiled order and its index maps) is prepared before the
    /// first change, so `OutOfMemory` leaves the graph unchanged. The nodes of `owner_id` that the plan keeps become
    /// orphaned. Removal runs from the highest index down, so the indices of the plan stay valid while it runs.
    fn applyPlan(self: *RenderGraph, owner_id: u64, plan: *const Plan, report: *TeardownReport) RenderGraphError!void {
        const alloc = self.allocator;
        var next: std.ArrayList(Step) = .empty;
        errdefer next.deinit(alloc);
        try self.compileInto(plan.hidden(), &next);
        const pass_map = try alloc.alloc(usize, plan.passes.len);
        defer alloc.free(pass_map);
        const extract_map = try alloc.alloc(usize, plan.extracts.len);
        defer alloc.free(extract_map);
        var kept: usize = 0;
        for (plan.passes, 0..) |removed, p| {
            pass_map[p] = kept;
            if (!removed) kept += 1;
        }
        kept = 0;
        for (plan.extracts, 0..) |removed, e| {
            extract_map[e] = kept;
            if (!removed) kept += 1;
        }
        for (next.items) |*step| {
            step.index = switch (step.kind) {
                .pass => pass_map[step.index],
                .extract => extract_map[step.index],
            };
        }

        for (self.passes.items, 0..) |*pass, p| {
            if (plan.passes[p] or pass.orphaned or pass.owner_id != owner_id) continue;
            pass.orphaned = true;
            report.orphaned_passes += 1;
        }
        for (self.extracts.records.items, 0..) |record, e| {
            if (plan.extracts[e] or record.orphaned or record.owner_id != owner_id) continue;
            self.extracts.markOrphaned(e);
            report.orphaned_extractors += 1;
        }
        for (self.resources.records.items, 0..) |record, r| {
            if (plan.resources[r] or record.orphaned or record.owner_id != owner_id) continue;
            self.resources.markOrphaned(r);
        }

        var r = self.resources.records.items.len;
        while (r > 0) {
            r -= 1;
            if (!plan.resources[r]) continue;
            self.resources.removeAt(r);
            report.resources += 1;
        }
        var p = self.passes.items.len;
        while (p > 0) {
            p -= 1;
            if (!plan.passes[p]) continue;
            var gone = self.passes.orderedRemove(p);
            gone.deinit(alloc);
            report.passes += 1;
        }
        var e = self.extracts.count();
        while (e > 0) {
            e -= 1;
            if (!plan.extracts[e]) continue;
            self.extracts.removeAt(e);
            report.extractors += 1;
        }
        self.order.deinit(alloc);
        self.order = next;
    }
};

/// Nodes hidden from one validation. A null slice hides nothing; otherwise entry `i` hides node `i`.
const Hidden = struct {
    passes: ?[]const bool = null,
    extracts: ?[]const bool = null,

    fn hidesPass(self: Hidden, index: usize) bool {
        const hidden = self.passes orelse return false;
        return hidden[index];
    }

    fn hidesExtract(self: Hidden, index: usize) bool {
        const hidden = self.extracts orelse return false;
        return hidden[index];
    }
};

/// Nodes and resources that one removal takes out. Every flag indexes the state the plan was made for, and the plan is
/// freed with `deinit`.
const Plan = struct {
    passes: []bool,
    extracts: []bool,
    resources: []bool,

    fn init(
        allocator: std.mem.Allocator,
        pass_count: usize,
        extract_count: usize,
        resource_count: usize,
    ) std.mem.Allocator.Error!Plan {
        const passes = try allocator.alloc(bool, pass_count);
        errdefer allocator.free(passes);
        const extracts = try allocator.alloc(bool, extract_count);
        errdefer allocator.free(extracts);
        const resources = try allocator.alloc(bool, resource_count);
        @memset(passes, false);
        @memset(extracts, false);
        @memset(resources, false);
        return .{ .passes = passes, .extracts = extracts, .resources = resources };
    }

    fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        allocator.free(self.passes);
        allocator.free(self.extracts);
        allocator.free(self.resources);
    }

    fn hidden(self: *const Plan) Hidden {
        return .{ .passes = self.passes, .extracts = self.extracts };
    }
};

/// Which nodes a removal considers: the nodes of `owner` (when set), and every orphaned node when `orphans` is set.
const Selector = struct {
    owner: ?u64,
    orphans: bool,

    fn selects(self: Selector, owner_id: u64, orphaned: bool) bool {
        if (self.owner) |owner| {
            if (owner_id == owner) return true;
        }
        return self.orphans and orphaned;
    }
};

/// Owned copy of a registered pass. An orphaned pass belongs to an owner that was torn down while another node still
/// needs it: it stays for validation and ordering, and its callback is never called.
const PassRecord = struct {
    name: []u8,
    owner_id: u64,
    scope: PassScope,
    failure: PassFailurePolicy,
    ctx: ?*anyopaque,
    execute: PassExecuteFn,
    after: [][]u8,
    before: [][]u8,
    inputs: [][]u8,
    outputs: [][]u8,
    orphaned: bool = false,

    /// Returns true when the pass lists `name` as an output.
    pub fn writes(self: PassRecord, name: []const u8) bool {
        return containsName(self.outputs, name);
    }

    fn init(allocator: std.mem.Allocator, desc: PassDescriptor) std.mem.Allocator.Error!PassRecord {
        const name = try allocator.dupe(u8, desc.name);
        errdefer allocator.free(name);
        const after = try dupeList(allocator, desc.after);
        errdefer freeList(allocator, after);
        const before = try dupeList(allocator, desc.before);
        errdefer freeList(allocator, before);
        const inputs = try dupeList(allocator, desc.inputs);
        errdefer freeList(allocator, inputs);
        const outputs = try dupeList(allocator, desc.outputs);
        return .{
            .name = name,
            .owner_id = desc.owner_id,
            .scope = desc.scope,
            .failure = desc.failure,
            .ctx = desc.ctx,
            .execute = desc.execute,
            .after = after,
            .before = before,
            .inputs = inputs,
            .outputs = outputs,
        };
    }

    fn deinit(self: *PassRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        freeList(allocator, self.after);
        freeList(allocator, self.before);
        freeList(allocator, self.inputs);
        freeList(allocator, self.outputs);
    }
};

fn dupeList(allocator: std.mem.Allocator, names: []const []const u8) std.mem.Allocator.Error![][]u8 {
    const out = try allocator.alloc([]u8, names.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |name| allocator.free(name);
        allocator.free(out);
    }
    for (names, 0..) |name, i| {
        out[i] = try allocator.dupe(u8, name);
        copied = i + 1;
    }
    return out;
}

fn freeList(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |name| allocator.free(name);
    allocator.free(list);
}

fn containsName(names: []const []u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}
