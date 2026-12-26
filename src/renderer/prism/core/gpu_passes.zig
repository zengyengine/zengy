//! Execution of external GPU passes in `RenderGraph` compiled order (`src/renderer/prism/core/gpu_passes.zig`).
//!
//! The graph owns ordering: every external pass is a `RenderGraph` pass whose position follows its
//! `after` / `before` edges and resource reads and writes. This module owns the matching GPU callbacks
//! and replays the compiled order while the renderer records its built-in passes. Before recording a
//! built-in pass, the renderer calls `advance` with that pass name; every external pass compiled ahead
//! of it is recorded at that moment. Built-in passes are chained by `after` edges, so their compiled
//! order equals the recording order even when a built-in is disabled for a view.
//!
//! Failure: a `skip_pass` failure rolls back only that pass. A pass also skips when a prerequisite did
//! not succeed in the same execution: an external pass named in `after`, or an external writer of a
//! plugin-owned resource it reads. Everything runs on the render thread.

const std = @import("std");
const render_graph = @import("render_graph.zig");
const extensions = @import("extensions.zig");

const RenderExtensionContext = extensions.RenderExtensionContext;

/// Registration request for the GPU callback of one graph pass.
pub const GpuPass = struct {
    /// Name of the `RenderGraph` pass this callback records.
    name: []const u8,
    /// Nonzero plugin owner.
    owner_id: u64,
    /// Declared attachment use, checked against the context before the callback runs.
    accesses: []const extensions.ExtensionResourceAccess = &.{},
    failure: extensions.RenderHookFailurePolicy = .abort_frame,
    ctx: ?*anyopaque = null,
    execute: extensions.RenderHookFn,
};

/// Position of one view's walk through the compiled graph. Obtain it with `Registry.begin`. It is only
/// valid while the graph is not mutated, so passes must not register or unload while they record.
pub const Cursor = struct {
    next: usize = 0,
    execution: u64,
};

const Record = struct {
    pass: GpuPass,
    succeeded_execution: u64 = 0,
};

/// Owner-scoped GPU callbacks of external graph passes. Owns every name it stores.
pub const Registry = struct {
    records: std.ArrayList(Record) = .empty,
    executions: u64 = 0,

    /// Releases the owned names.
    pub fn deinit(self: *Registry, allocator: std.mem.Allocator) void {
        for (self.records.items) |record| free(allocator, record.pass);
        self.records.deinit(allocator);
    }

    /// Number of registered GPU passes.
    pub fn count(self: *const Registry) usize {
        return self.records.items.len;
    }

    /// Stores the callback of the graph pass `pass.name`. Errors: `DuplicateGpuPass`,
    /// `DuplicateExtensionResourceAccess`, `OutOfMemory`.
    pub fn register(self: *Registry, allocator: std.mem.Allocator, pass: GpuPass) !void {
        if (self.find(pass.name) != null) return error.DuplicateGpuPass;
        for (pass.accesses, 0..) |access, i| {
            for (pass.accesses[0..i]) |previous| {
                if (previous.resource == access.resource) return error.DuplicateExtensionResourceAccess;
            }
        }
        const name = try allocator.dupe(u8, pass.name);
        errdefer allocator.free(name);
        const accesses = try allocator.dupe(extensions.ExtensionResourceAccess, pass.accesses);
        errdefer allocator.free(accesses);
        var owned = pass;
        owned.name = name;
        owned.accesses = accesses;
        try self.records.append(allocator, .{ .pass = owned });
    }

    /// Removes the callback named `name`. Returns false when there is none.
    pub fn unregister(self: *Registry, allocator: std.mem.Allocator, name: []const u8) bool {
        for (self.records.items, 0..) |record, index| {
            if (!std.mem.eql(u8, record.pass.name, name)) continue;
            free(allocator, self.records.orderedRemove(index).pass);
            return true;
        }
        return false;
    }

    /// Removes every callback of `owner_id` and returns how many were removed.
    pub fn unregisterByOwner(self: *Registry, allocator: std.mem.Allocator, owner_id: u64) usize {
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.records.items.len) {
            if (self.records.items[index].pass.owner_id == owner_id) {
                free(allocator, self.records.orderedRemove(index).pass);
                removed += 1;
            } else index += 1;
        }
        return removed;
    }

    /// Starts the walk of one view.
    pub fn begin(self: *Registry) Cursor {
        self.executions += 1;
        return .{ .execution = self.executions };
    }

    /// Records every not yet visited external pass compiled before the built-in pass `before`, or all
    /// remaining ones when `before` is null. A `before` already behind the cursor records nothing.
    /// `context` describes the attachments available at this position. Returns the passes recorded.
    /// Errors: those of an `abort_frame` pass.
    pub fn advance(
        self: *Registry,
        graph: *const render_graph.RenderGraph,
        cursor: *Cursor,
        before: ?[]const u8,
        context: *RenderExtensionContext,
    ) !usize {
        const steps = graph.compiled();
        var end = steps.len;
        if (before) |boundary| {
            for (steps, 0..) |step, index| {
                if (step.kind != .pass) continue;
                const pass = graph.passes.items[step.index];
                if (pass.owner_id == 0 and std.mem.eql(u8, pass.name, boundary)) {
                    end = index;
                    break;
                }
            }
        }
        var ran: usize = 0;
        while (cursor.next < end) {
            const step = steps[cursor.next];
            cursor.next += 1;
            if (step.kind != .pass) continue;
            const pass = graph.passes.items[step.index];
            if (pass.owner_id == 0 or pass.orphaned) continue;
            const record = self.find(pass.name) orelse continue;
            if (!self.prerequisitesMet(graph, step.index, cursor.execution)) continue;
            if (try run(record, context)) {
                record.succeeded_execution = cursor.execution;
                ran += 1;
            }
        }
        return ran;
    }

    fn run(record: *const Record, context: *RenderExtensionContext) !bool {
        const recorder = context.frame.recorder;
        const mark = recorder.mark();
        const was_color_used = context.frame.color_target_used;
        const failure: anyerror = blk: {
            extensions.validateAccesses(record.pass.accesses, context.*) catch |err| break :blk err;
            record.pass.execute(record.pass.ctx, context) catch |err| break :blk err;
            if (recorder.open_render_pass or recorder.open_compute_pass) break :blk error.RenderHookPassLeftOpen;
            return true;
        };
        recorder.rollbackTo(mark);
        context.frame.color_target_used = was_color_used;
        if (record.pass.failure == .abort_frame) return failure;
        if (context.failures) |failures| failures.report(record.pass.owner_id, record.pass.name, failure);
        return false;
    }

    fn prerequisitesMet(self: *Registry, graph: *const render_graph.RenderGraph, pass_index: usize, execution: u64) bool {
        const pass = graph.passes.items[pass_index];
        for (pass.after) |name| {
            // Built-in passes are not tracked here: they either record or abort the frame.
            if (graph.passIsHost(name)) continue;
            const prerequisite = self.find(name) orelse {
                // A pass without a GPU callback only orders others, so there is nothing to wait for. A pass whose
                // plugin was unloaded can no longer succeed.
                if (graph.passIsOrphaned(name)) return false;
                continue;
            };
            if (prerequisite.succeeded_execution != execution) return false;
        }
        for (pass.inputs) |input| {
            const resource = graph.resources.find(input) orelse return false;
            if (resource.owner_id == 0) continue;
            for (graph.passes.items, 0..) |writer, index| {
                if (index == pass_index or writer.owner_id == 0 or !writer.writes(input)) continue;
                const record = self.find(writer.name) orelse continue;
                // A writer ordered after this reader is not its producer.
                if (!graph.runsBefore(index, pass_index)) continue;
                if (record.succeeded_execution != execution) return false;
            }
        }
        return true;
    }

    fn find(self: *Registry, name: []const u8) ?*Record {
        for (self.records.items) |*record| {
            if (std.mem.eql(u8, record.pass.name, name)) return record;
        }
        return null;
    }

    fn free(allocator: std.mem.Allocator, pass: GpuPass) void {
        allocator.free(pass.name);
        allocator.free(pass.accesses);
    }
};
