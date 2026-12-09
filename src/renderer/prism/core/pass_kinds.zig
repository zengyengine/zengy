//! Built-in pass table (`src/renderer/prism/core/pass_kinds.zig`, A07.2).
//!
//! One table maps each `PassKind` the renderer uses to a named pass of `RenderGraph`, with the render resources the pass
//! reads (`inputs`) and writes (`outputs`). `registerBuiltins` declares those resources and registers the passes as host
//! passes (owner 0). `custom` has no row: it is reserved for graph-only tools.
//!
//! Order: the rows are in the order that `prism.buildDefaultForwardPlusGraph` compiles to, which is the order the
//! renderer records these passes. `RenderGraph` breaks ties by name, so every registered row names the row before it as
//! its `after` edge, and that pins the order. The data edges come from `inputs` and `outputs` and are validated by the
//! graph. The tests compare the declared accesses with the renderer's access tables and the compiled order with
//! `PassGraph.compile`.
//!
//! Ownership: the table and the resource list are static, and `registerBuiltins` copies every name into the graph.
//! Errors are those of `RenderGraph.declareResource` and `RenderGraph.registerPass`. Call `registerBuiltins` once on a
//! graph that holds no built-in names: on error a prefix of the table may already be registered.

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
    .{ .name = "hdr_color" },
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

fn noopExecute(_: ?*anyopaque, _: *const extract.ExtractRegistry) anyerror!void {}
