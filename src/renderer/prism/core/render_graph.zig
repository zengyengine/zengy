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
//!    second writer is rejected with `DuplicateWriterWithoutOrder`.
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
//! `deinit` removes from the borrowed registry the extractors this graph registered, so the registry must outlive the
//! graph. Passes hold no GPU objects here, so there is no retirement step; callers that own GPU state release it after
//! `unloadOwner` returns.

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

/// Counts returned by `unloadOwner`.
pub const UnloadReport = struct {
    passes: usize = 0,
    extractors: usize = 0,
    resources: usize = 0,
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
        if (self.passIndex(desc.name, null) != null) return error.DuplicatePass;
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
    /// the remaining graph would not validate without them. Errors: `InvalidOwner` for owner 0, `OwnerInUse`,
    /// `OutOfMemory`.
    pub fn unloadOwner(self: *RenderGraph, owner_id: u64) RenderGraphError!UnloadReport {
        if (owner_id == 0) return error.InvalidOwner;
        var trial: std.ArrayList(Step) = .empty;
        defer trial.deinit(self.allocator);
        self.compileInto(owner_id, &trial) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.OwnerInUse,
        };

        var report = UnloadReport{};
        var i: usize = 0;
        while (i < self.passes.items.len) {
            if (self.passes.items[i].owner_id != owner_id) {
                i += 1;
                continue;
            }
            var removed = self.passes.orderedRemove(i);
            removed.deinit(self.allocator);
            report.passes += 1;
        }
        report.extractors = self.extracts.unregisterOwner(owner_id);
        report.resources = self.resources.removeOwner(owner_id);
        try self.refreshOrder();
        return report;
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
        try self.compileInto(null, &next);
        self.order.deinit(self.allocator);
        self.order = next;
    }

    /// Validates the graph with the owner `exclude` hidden (null hides nothing) and writes its compiled order to `out`.
    /// `out` must be empty. It is written only when the graph validates.
    fn compileInto(self: *const RenderGraph, exclude: ?u64, out: *std.ArrayList(Step)) RenderGraphError!void {
        const alloc = self.allocator;
        const ext_count = self.extracts.count();
        const pass_count = self.passes.items.len;
        const n = ext_count + pass_count;

        // Node ids: extractors 0..ext_count, then passes. Hidden nodes have no edges and are skipped below.
        const visible = try alloc.alloc(bool, n);
        defer alloc.free(visible);
        for (self.extracts.records.items, 0..) |record, e| visible[e] = !isExcluded(record.owner_id, exclude);
        for (self.passes.items, 0..) |pass, p| visible[ext_count + p] = !isExcluded(pass.owner_id, exclude);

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
                const q = self.passIndex(name, exclude) orelse return error.UnknownPass;
                if (q == p) return error.CyclicPassDependency;
                edge[(ext_count + q) * n + me] = true;
            }
            for (pass.before) |name| {
                const q = self.passIndex(name, exclude) orelse return error.UnknownPass;
                if (q == p) return error.CyclicPassDependency;
                edge[me * n + ext_count + q] = true;
            }
            for (pass.inputs) |name| {
                _ = self.visibleResource(name, exclude) orelse return error.UnknownResource;
            }
            for (pass.outputs) |name| {
                const resource = self.visibleResource(name, exclude) orelse return error.UnknownResource;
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
                    if (!reach[a * n + b] and !reach[b * n + a]) return error.DuplicateWriterWithoutOrder;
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
                const resource = self.visibleResource(name, exclude) orelse return error.UnknownResource;
                var producers: usize = 0;
                // The extractor of an `extracted` resource is a producer; its edge is already in `edge`.
                if (resource.kind == .extracted) producers += 1;
                for (self.passes.items, 0..) |writer, w| {
                    const wn = ext_count + w;
                    if (w == p or !visible[wn] or !containsName(writer.outputs, name)) continue;
                    if (reach[me * n + wn]) continue;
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

    fn nodeBefore(self: *const RenderGraph, a: usize, b: usize) bool {
        const ext_count = self.extracts.count();
        const a_is_extract = a < ext_count;
        const b_is_extract = b < ext_count;
        if (a_is_extract != b_is_extract) return a_is_extract;
        const a_name = if (a_is_extract) self.extracts.records.items[a].name else self.passes.items[a - ext_count].name;
        const b_name = if (b_is_extract) self.extracts.records.items[b].name else self.passes.items[b - ext_count].name;
        return std.mem.lessThan(u8, a_name, b_name);
    }

    fn passIndex(self: *const RenderGraph, name: []const u8, exclude: ?u64) ?usize {
        for (self.passes.items, 0..) |pass, i| {
            if (isExcluded(pass.owner_id, exclude)) continue;
            if (std.mem.eql(u8, pass.name, name)) return i;
        }
        return null;
    }

    fn visibleResource(self: *const RenderGraph, name: []const u8, exclude: ?u64) ?*const render_resources.ResourceRecord {
        const resource = self.resources.find(name) orelse return null;
        if (isExcluded(resource.owner_id, exclude)) return null;
        return resource;
    }
};

/// Owned copy of a registered pass.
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

fn isExcluded(owner_id: u64, exclude: ?u64) bool {
    const hidden = exclude orelse return false;
    return owner_id == hidden;
}
