//! Built-in pass table (`src/renderer/prism/core/pass_kinds.zig`, A07.2).
//!
//! One table maps each `PassKind` the renderer uses to a named pass of `RenderGraph`, with the render resources the pass
//! reads (`inputs`) and writes (`outputs`). `registerBuiltins` declares those resources and registers the passes as host
//! passes (owner 0). `custom` has no row: it is reserved for graph-only tools.
//!
//! Order: the rows are in the order that `prism.buildDefaultForwardPlusGraph` compiles to, which is the order the
//! renderer records these passes. `RenderGraph` breaks ties by name, so every registered row names the row before it as
//! its `after` edge, and that pins the order. The data edges come from `inputs` and `outputs` and are validated by the
//! graph.
//!
//! The PBR recorder takes its `PassGraph` from this table: `buildPassGraph` copies the selected built-in passes of a
//! `RenderGraph` in compiled order, with their resources. The tests compare the declared accesses with
//! `buildDefaultForwardPlusGraph` and the PBR subset with the access table that the recorder used before A07.2.
//!
//! Ownership: the table and the resource list are static, and `registerBuiltins` copies every name into the graph.
//! Errors are those of `RenderGraph.declareResource` and `RenderGraph.registerPass`. Call `registerBuiltins` once on a
//! graph that holds no built-in names: on error a prefix of the table may already be registered.

const std = @import("std");
const pass_graph = @import("pass_graph.zig");
const render_graph = @import("render_graph.zig");
const render_resources = @import("render_resources.zig");
const extract = @import("extract.zig");

/// Kind of a built-in pass, shared with `pass_graph.zig`.
pub const PassKind = pass_graph.PassKind;

/// One row of the built-in table.
pub const Entry = struct {
    /// Kind the renderer records this pass under.
    kind: PassKind,
    /// Name of the pass in the graph. Same name as the pass in `prism.buildDefaultForwardPlusGraph`.
    name: []const u8,
    /// Scope recorded for the pass.
    scope: pass_graph.PassScope,
    /// Render resources the pass reads.
    inputs: []const []const u8,
    /// Render resources the pass writes.
    outputs: []const []const u8,
};

/// Render resources declared before the passes. `swapchain_color` is host-owned, and the TAA histories are imported
/// (persistent, filled before the graph runs).
pub const resources = [_]render_resources.ResourceDesc{
    .{ .name = "shadow_atlas" },
    .{ .name = "depth_prepass" },
    .{ .name = "ssao_blur" },
    .{ .name = "hdr_color", .shared_writes = true },
    .{ .name = "bloom_mip0" },
    .{ .name = "swapchain_color", .kind = .host },
    .{ .name = "exposure" },
    .{ .name = "local_shadow_atlas" },
    .{ .name = "dynamic_gi" },
    .{ .name = "motion_vectors" },
    .{ .name = "taa_color_history", .imported = true },
    .{ .name = "taa_depth_history", .imported = true },
};

/// The built-in passes in renderer order. Each access list matches the access table of the same pass in
/// `prism.buildDefaultForwardPlusGraph` with every feature enabled (the Forward+ variant with shadows and SSAO).
pub const table = [_]Entry{
    .{ .kind = .shadows, .name = "Shadow", .scope = .light, .inputs = &.{}, .outputs = &.{"shadow_atlas"} },
    .{ .kind = .local_shadows, .name = "Local Shadows", .scope = .light, .inputs = &.{}, .outputs = &.{"local_shadow_atlas"} },
    .{ .kind = .dynamic_gi, .name = "Dynamic GI", .scope = .view, .inputs = &.{}, .outputs = &.{"dynamic_gi"} },
    .{ .kind = .depth_ssao, .name = "SSAO", .scope = .view, .inputs = &.{}, .outputs = &.{ "depth_prepass", "ssao_blur" } },
    .{ .kind = .sky, .name = "Sky", .scope = .view, .inputs = &.{}, .outputs = &.{"hdr_color"} },
    .{
        .kind = .opaque_lighting,
        .name = "Forward+",
        .scope = .view,
        .inputs = &.{ "shadow_atlas", "local_shadow_atlas", "dynamic_gi", "ssao_blur", "hdr_color" },
        .outputs = &.{ "hdr_color", "motion_vectors" },
    },
    .{ .kind = .screen_transport, .name = "Screen Transport", .scope = .view, .inputs = &.{"hdr_color"}, .outputs = &.{"hdr_color"} },
    .{ .kind = .volumetric, .name = "Volumetric", .scope = .view, .inputs = &.{"hdr_color"}, .outputs = &.{"hdr_color"} },
    .{
        .kind = .temporal_resolve,
        .name = "Temporal Resolve",
        .scope = .view,
        .inputs = &.{ "depth_prepass", "hdr_color", "motion_vectors", "taa_color_history", "taa_depth_history" },
        .outputs = &.{ "hdr_color", "taa_color_history", "taa_depth_history" },
    },
    .{ .kind = .motion_blur, .name = "Motion Blur", .scope = .view, .inputs = &.{ "hdr_color", "depth_prepass", "motion_vectors" }, .outputs = &.{"hdr_color"} },
    .{ .kind = .depth_of_field, .name = "Depth of Field", .scope = .view, .inputs = &.{ "hdr_color", "depth_prepass" }, .outputs = &.{"hdr_color"} },
    .{ .kind = .auto_exposure, .name = "Auto Exposure", .scope = .view, .inputs = &.{"hdr_color"}, .outputs = &.{"exposure"} },
    .{ .kind = .bloom, .name = "Bloom", .scope = .view, .inputs = &.{"hdr_color"}, .outputs = &.{"bloom_mip0"} },
    .{ .kind = .post_process, .name = "PostFX", .scope = .view, .inputs = &.{ "hdr_color", "bloom_mip0", "exposure" }, .outputs = &.{"swapchain_color"} },
};

/// Returns the row of `kind`, or null for `custom`, which has no built-in pass. Never fails.
pub fn entryFor(kind: PassKind) ?*const Entry {
    for (&table) |*entry| {
        if (entry.kind == kind) return entry;
    }
    return null;
}

/// Declares `resources` and registers `table` in order on `graph`, as host passes (owner 0). The executors are no-ops:
/// the renderer keeps the pass bodies, and the graph only validates and orders the passes.
/// Errors: those of `RenderGraph.declareResource` and `RenderGraph.registerPass`. See the module comment for partial
/// registration on error.
pub fn registerBuiltins(graph: *render_graph.RenderGraph) render_graph.RenderGraphError!void {
    for (resources) |desc| try graph.declareResource(desc);
    var after_storage: [1][]const u8 = undefined;
    var previous: ?[]const u8 = null;
    for (table) |entry| {
        const after: []const []const u8 = if (previous) |name| blk: {
            after_storage[0] = name;
            break :blk &after_storage;
        } else &.{};
        try graph.registerPass(.{
            .name = entry.name,
            .owner_id = 0,
            .scope = entry.scope,
            .after = after,
            .inputs = entry.inputs,
            .outputs = entry.outputs,
            .execute = noopExecute,
        });
        previous = entry.name;
    }
}

/// Errors of `buildPassGraph`, in addition to the allocator errors of `PassGraph`.
pub const BuildError = error{
    /// A requested kind has no built-in pass in the graph, so a frame cannot be recorded from it.
    MissingBuiltinPass,
    /// A selected pass names a resource the graph does not declare. A graph that validated its passes never does this.
    UnknownResource,
};

/// Builds the `PassGraph` that records the built-in passes of `kinds`, in the compiled order of `graph` (A07.2).
///
/// The selected passes are taken from `graph.compiled()`, so their order is the order that the RenderGraph validated,
/// and an unselected pass (an extension, or a built-in whose kind is not in `kinds`) is left out. Every resource that a
/// selected pass names becomes a `PassGraph` resource under its RenderGraph name. A pass access is `read` when the pass
/// lists the resource only as input, `write` when only as output, and `read_write` when both. A resource starts in an
/// external state when it is imported, or when a writer of it in `graph` is not selected, so its initial content comes
/// from outside the selection. The whole graph was validated already, so the selection does not check read-before-write.
///
/// Ownership: the returned graph borrows the names of `graph`, which stay valid until the next mutation of `graph`. It
/// keeps the access lists that `arena` allocated, so `arena` must outlive the returned graph. The caller frees the graph
/// with `PassGraph.deinit`. Errors: `MissingBuiltinPass` when a kind has no built-in pass in `graph`, `UnknownResource`,
/// and `OutOfMemory`; on error no graph is returned.
pub fn buildPassGraph(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    graph: *const render_graph.RenderGraph,
    kinds: []const PassKind,
) (std.mem.Allocator.Error || BuildError)!pass_graph.PassGraph {
    for (kinds) |kind| {
        if (!hasBuiltin(graph, kind)) return error.MissingBuiltinPass;
    }
    var out = pass_graph.PassGraph.init(allocator);
    errdefer out.deinit();
    for (graph.compiled()) |step| {
        if (step.kind != .pass) continue;
        const pass = graph.passes.items[step.index];
        const kind = builtinKindOf(pass.owner_id, pass.name) orelse continue;
        if (!containsKind(kinds, kind)) continue;
        // Each name adds at most one access, so inputs plus outputs bound the list.
        const accesses = try arena.alloc(pass_graph.PassResourceAccess, pass.inputs.len + pass.outputs.len);
        var count: usize = 0;
        for (pass.inputs) |name| try addAccess(&out, graph, accesses, &count, name, kinds, .read);
        for (pass.outputs) |name| try addAccess(&out, graph, accesses, &count, name, kinds, .write);
        _ = try out.addPass(.{
            .name = pass.name,
            .kind = kind,
            .scope = pass.scope,
            .failure_policy = pass.failure,
            .accesses = accesses[0..count],
        });
    }
    return out;
}

/// Returns the kind of the built-in row named `name` when the pass belongs to the host (owner 0), or null otherwise.
fn builtinKindOf(owner_id: u64, name: []const u8) ?PassKind {
    if (owner_id != 0) return null;
    for (&table) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.kind;
    }
    return null;
}

/// Returns true when `graph` holds a built-in pass of `kind`.
fn hasBuiltin(graph: *const render_graph.RenderGraph, kind: PassKind) bool {
    for (graph.passes.items) |pass| {
        if (builtinKindOf(pass.owner_id, pass.name) == kind) return true;
    }
    return false;
}

fn containsKind(kinds: []const PassKind, kind: PassKind) bool {
    for (kinds) |candidate| {
        if (candidate == kind) return true;
    }
    return false;
}

fn containsName(names: []const []u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// Returns true when a pass of `graph` that is not selected writes the resource `name`: an extension, or a built-in
/// whose kind is not in `kinds`.
fn hasUnselectedWriter(graph: *const render_graph.RenderGraph, name: []const u8, kinds: []const PassKind) bool {
    for (graph.passes.items) |writer| {
        if (!containsName(writer.outputs, name)) continue;
        const kind = builtinKindOf(writer.owner_id, writer.name) orelse return true;
        if (!containsKind(kinds, kind)) return true;
    }
    return false;
}

/// Returns the `PassGraph` id of the RenderGraph resource `name`, declaring it in `out` on first use.
fn resourceId(
    out: *pass_graph.PassGraph,
    graph: *const render_graph.RenderGraph,
    name: []const u8,
    kinds: []const PassKind,
) (std.mem.Allocator.Error || BuildError)!pass_graph.ResourceId {
    for (out.resources.items, 0..) |desc, index| {
        if (std.mem.eql(u8, desc.name, name)) return @intCast(index);
    }
    const record = graph.resources.find(name) orelse return error.UnknownResource;
    // An extracted lane is written by its extractor, which runs before every pass, so it starts external as well.
    const external = record.imported or record.kind == .extracted or hasUnselectedWriter(graph, name, kinds);
    return out.declareResource(.{ .name = record.name, .external_initial_state = external });
}

/// Adds one access of `usage` to `name` to `list[0..count.*]`. A second use of the same resource becomes `read_write`.
fn addAccess(
    out: *pass_graph.PassGraph,
    graph: *const render_graph.RenderGraph,
    list: []pass_graph.PassResourceAccess,
    count: *usize,
    name: []const u8,
    kinds: []const PassKind,
    usage: pass_graph.ResourceUsage,
) (std.mem.Allocator.Error || BuildError)!void {
    const id = try resourceId(out, graph, name, kinds);
    for (list[0..count.*]) |*access| {
        if (access.resource != id) continue;
        if (access.usage != usage) access.usage = .read_write;
        return;
    }
    list[count.*] = .{ .resource = id, .usage = usage };
    count.* += 1;
}

fn noopExecute(_: ?*anyopaque, _: *const extract.ExtractRegistry) anyerror!void {}
