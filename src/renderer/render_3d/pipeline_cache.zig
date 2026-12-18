//! Agnostic asynchronous pipeline specialization cache for 3D, 2D, UI, and Compute pipelines.
//!
//! Decouples frame-time pipeline lookup (`request`) from backend shader/PSO compilation
//! (`processQueue`), deduplicating specialization requests by `(spec_hash, kind)` and
//! providing non-blocking fallback to `last_valid_handle` or a configured `fallback_handle`
//! while compilation is queued, in-flight, or failed.
//!
//! Replaced pipeline handles are never destroyed immediately; they are retired through
//! `SubmissionRetirementQueue(u64)` and collected only once their `last_used_serial` has
//! completed on the GPU.

const std = @import("std");
const materials = @import("materials.zig");
const shaders = @import("shaders.zig");

/// Opaque backend pipeline identifier.
pub const PipelineId = u64;

/// Pipeline domain served by `PipelineCache`.
pub const PipelineKind = enum {
    render_3d,
    render_2d,
    ui,
    compute,
};

/// Compilation lifecycle state of a cached pipeline entry.
pub const PipelineStatus = enum {
    queued,
    creating,
    ready,
    failed,
};

/// Background priority used by `prewarm` during scene load.
pub const BACKGROUND_PRIORITY: u8 = 0;

/// Default priority for standard runtime pipeline requests.
pub const NORMAL_PRIORITY: u8 = 128;

/// High priority for critical visible-on-screen pipeline requests.
pub const HIGH_PRIORITY: u8 = 255;

/// Agnostic pipeline specialization key used to request and compile pipelines.
pub const PipelineCacheKey = struct {
    kind: PipelineKind = .render_3d,
    spec_hash: u64,
    shader_id: u64 = 0,
    secondary_shader_id: u64 = 0,
    shader_revision: u32 = 1,
    secondary_shader_revision: u32 = 1,
    pass_kind: materials.PassKind = .forward,

    /// Builds a `PipelineCacheKey` from a 3D `MaterialSpecializationKey`.
    pub fn fromMaterialSpecialization(spec: materials.MaterialSpecializationKey, kind: PipelineKind) PipelineCacheKey {
        return .{
            .kind = kind,
            .spec_hash = spec.hash(),
            .shader_id = spec.vertex_shader_id,
            .secondary_shader_id = spec.fragment_shader_id,
            .shader_revision = spec.vertex_revision,
            .secondary_shader_revision = spec.fragment_revision,
            .pass_kind = spec.pass_kind,
        };
    }
};

/// Deduplication key combining `spec_hash` and `kind`.
pub const CacheLookupKey = struct {
    spec_hash: u64,
    kind: PipelineKind,
};

/// Tracked state for a single specialized pipeline in `PipelineCache`.
pub const PipelineStateEntry = struct {
    status: PipelineStatus = .queued,
    diagnostic: ?[]const u8 = null,
    pipeline_handle: ?u64 = null,
    last_valid_handle: ?u64 = null,
    shader_id: u64 = 0,
    secondary_shader_id: u64 = 0,
    shader_revision: u32 = 1,
    secondary_shader_revision: u32 = 1,
    spec_hash: u64,
    kind: PipelineKind = .render_3d,
    pass_kind: materials.PassKind = .forward,
    priority: u8 = NORMAL_PRIORITY,
    enqueue_seq: u64 = 0,
    last_used_serial: u64 = 0,
};

/// Summary counters and live state counts reported by `PipelineCache.stats`.
pub const PipelineCacheStats = struct {
    queued_count: usize = 0,
    creating_count: usize = 0,
    ready_count: usize = 0,
    failed_count: usize = 0,
    total_compiles: u64 = 0,
    cache_hits: u64 = 0,
    fallback_uses: u64 = 0,
};

/// Backend pipeline compilation callback invoked by `PipelineCache.processQueue`.
pub const CompileFn = *const fn (*anyopaque, PipelineCacheKey) anyerror!u64;

/// Backend pipeline destruction callback invoked when retiring or freeing handles.
pub const DestroyFn = *const fn (u64) void;

/// Budgeted, non-blocking pipeline specialization cache shared across 3D, 2D, UI, and Compute.
pub const PipelineCache = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(PipelineStateEntry) = .empty,
    lookup: std.AutoHashMapUnmanaged(CacheLookupKey, usize) = .empty,
    retirement_queue: shaders.SubmissionRetirementQueue(u64),
    fallback_handle: ?u64 = null,
    current_serial: u64 = 0,
    next_enqueue_seq: u64 = 1,
    total_compiles: u64 = 0,
    cache_hits: u64 = 0,
    fallback_uses: u64 = 0,

    /// Initializes an empty `PipelineCache` with an optional global `fallback_handle`.
    pub fn init(allocator: std.mem.Allocator, fallback_handle: ?u64) PipelineCache {
        return .{
            .allocator = allocator,
            .retirement_queue = shaders.SubmissionRetirementQueue(u64).init(allocator),
            .fallback_handle = fallback_handle,
        };
    }

    /// Releases all cache storage, owned diagnostics, and any pending/live handles via `destroy_fn`.
    pub fn deinit(self: *PipelineCache, destroy_fn: ?DestroyFn) void {
        for (self.entries.items) |*entry| {
            if (entry.diagnostic) |diag| {
                self.allocator.free(diag);
                entry.diagnostic = null;
            }
            if (destroy_fn) |dfn| {
                if (entry.last_valid_handle) |h| {
                    dfn(h);
                } else if (entry.pipeline_handle) |h| {
                    dfn(h);
                }
            }
        }
        self.entries.deinit(self.allocator);
        self.lookup.deinit(self.allocator);
        if (destroy_fn) |dfn| {
            self.retirement_queue.deinit(dfn);
        } else {
            self.retirement_queue.pending.deinit(self.allocator);
        }
    }

    /// Updates the global fallback pipeline handle returned when no compiled or previous handle exists.
    pub fn setFallbackHandle(self: *PipelineCache, fallback_handle: ?u64) void {
        self.fallback_handle = fallback_handle;
    }

    /// Records the active GPU submission serial used to tag handle usage for safe retirement.
    pub fn setSubmissionSerial(self: *PipelineCache, serial: u64) void {
        self.current_serial = serial;
    }

    /// Requests a pipeline for `key` at `priority` without blocking.
    ///
    /// Deduplicates by `(key.spec_hash, key.kind)`. If the pipeline is `.ready`, returns its
    /// handle and records a cache hit. Otherwise upgrades queued priority if higher, and
    /// immediately returns `last_valid_handle` or `fallback_handle`.
    pub fn request(self: *PipelineCache, key: PipelineCacheKey, priority: u8) !?u64 {
        const lookup_key = CacheLookupKey{ .spec_hash = key.spec_hash, .kind = key.kind };
        if (self.lookup.get(lookup_key)) |idx| {
            const entry = &self.entries.items[idx];
            if (entry.status == .ready) {
                if (entry.pipeline_handle) |handle| {
                    entry.last_used_serial = self.current_serial;
                    self.cache_hits += 1;
                    return handle;
                }
            }
            if (entry.status == .queued and priority > entry.priority) {
                entry.priority = priority;
            }
            if (entry.last_valid_handle) |valid| {
                entry.last_used_serial = self.current_serial;
                self.fallback_uses += 1;
                return valid;
            }
            if (self.fallback_handle) |fb| {
                self.fallback_uses += 1;
                return fb;
            }
            return null;
        }

        const idx = self.entries.items.len;
        try self.entries.append(self.allocator, .{
            .status = .queued,
            .shader_id = key.shader_id,
            .secondary_shader_id = key.secondary_shader_id,
            .shader_revision = key.shader_revision,
            .secondary_shader_revision = key.secondary_shader_revision,
            .spec_hash = key.spec_hash,
            .kind = key.kind,
            .pass_kind = key.pass_kind,
            .priority = priority,
            .enqueue_seq = self.takeEnqueueSeq(),
        });
        errdefer _ = self.entries.pop();
        try self.lookup.put(self.allocator, lookup_key, idx);

        if (self.fallback_handle) |fb| {
            self.fallback_uses += 1;
            return fb;
        }
        return null;
    }

    /// Enqueues a batch of pipeline keys at `BACKGROUND_PRIORITY` during scene load.
    pub fn prewarm(self: *PipelineCache, keys: []const PipelineCacheKey) !void {
        for (keys) |key| {
            const lookup_key = CacheLookupKey{ .spec_hash = key.spec_hash, .kind = key.kind };
            if (self.lookup.contains(lookup_key)) continue;

            const idx = self.entries.items.len;
            try self.entries.append(self.allocator, .{
                .status = .queued,
                .shader_id = key.shader_id,
                .secondary_shader_id = key.secondary_shader_id,
                .shader_revision = key.shader_revision,
                .secondary_shader_revision = key.secondary_shader_revision,
                .spec_hash = key.spec_hash,
                .kind = key.kind,
                .pass_kind = key.pass_kind,
                .priority = BACKGROUND_PRIORITY,
                .enqueue_seq = self.takeEnqueueSeq(),
            });
            errdefer _ = self.entries.pop();
            try self.lookup.put(self.allocator, lookup_key, idx);
        }
    }

    /// Compiles up to `max_compiles` queued pipelines in descending priority order (FIFO on ties).
    ///
    /// Transitions entries `queued -> creating -> ready | failed`, updates `last_valid_handle`
    /// on success, and retires any replaced handle via `SubmissionRetirementQueue`.
    pub fn processQueue(
        self: *PipelineCache,
        max_compiles: usize,
        compile_ctx: *anyopaque,
        compile_fn: CompileFn,
    ) !void {
        if (max_compiles == 0) return;

        var compiled: usize = 0;
        while (compiled < max_compiles) : (compiled += 1) {
            const next_idx = self.selectNextQueuedIndex() orelse break;
            const entry = &self.entries.items[next_idx];
            entry.status = .creating;

            const key = PipelineCacheKey{
                .kind = entry.kind,
                .spec_hash = entry.spec_hash,
                .shader_id = entry.shader_id,
                .secondary_shader_id = entry.secondary_shader_id,
                .shader_revision = entry.shader_revision,
                .secondary_shader_revision = entry.secondary_shader_revision,
                .pass_kind = entry.pass_kind,
            };

            self.total_compiles += 1;
            if (compile_fn(compile_ctx, key)) |new_handle| {
                if (entry.diagnostic) |diag| {
                    self.allocator.free(diag);
                    entry.diagnostic = null;
                }
                if (entry.last_valid_handle) |old_handle| {
                    if (old_handle != new_handle) {
                        try self.retirement_queue.retire(old_handle, entry.last_used_serial);
                    }
                }
                entry.pipeline_handle = new_handle;
                entry.last_valid_handle = new_handle;
                entry.status = .ready;
            } else |err| {
                if (entry.diagnostic) |diag| {
                    self.allocator.free(diag);
                    entry.diagnostic = null;
                }
                entry.diagnostic = self.allocator.dupe(u8, @errorName(err)) catch null;
                entry.pipeline_handle = null;
                entry.status = .failed;
            }
        }
    }

    /// Removes all cache references to a handle owned by an external retirement queue.
    /// Future requests for these specializations are compiled again.
    pub fn forgetHandle(self: *PipelineCache, handle: u64) void {
        for (self.entries.items) |*entry| {
            if (entry.pipeline_handle != handle and entry.last_valid_handle != handle) continue;
            _ = self.lookup.remove(.{ .spec_hash = entry.spec_hash, .kind = entry.kind });
            entry.pipeline_handle = null;
            entry.last_valid_handle = null;
            entry.status = .failed;
        }
    }

    /// Marks entries referencing `shader_id` stale and re-queues them at `new_revision`.
    ///
    /// Preserves `last_valid_handle` on each entry so rendering continues uninterrupted until
    /// the new shader revision compiles successfully.
    pub fn invalidateShader(self: *PipelineCache, shader_id: u64, new_revision: u32) void {
        if (shader_id == 0) return;
        for (self.entries.items) |*entry| {
            const matches_primary = entry.shader_id == shader_id;
            const matches_secondary = entry.secondary_shader_id == shader_id;
            if (!matches_primary and !matches_secondary) continue;

            if (matches_primary) entry.shader_revision = new_revision;
            if (matches_secondary) entry.secondary_shader_revision = new_revision;

            if (entry.diagnostic) |diag| {
                self.allocator.free(diag);
                entry.diagnostic = null;
            }
            entry.pipeline_handle = null;
            entry.status = .queued;
            entry.enqueue_seq = self.takeEnqueueSeq();
        }
    }

    /// Destroys retired pipeline handles whose `last_used_serial <= completed_serial`.
    pub fn collectRetired(self: *PipelineCache, completed_serial: u64, destroy_fn: DestroyFn) void {
        self.retirement_queue.collect(completed_serial, destroy_fn);
    }

    /// Returns a snapshot of the `PipelineStateEntry` for `(spec_hash, kind)`, if present.
    pub fn getEntry(self: *const PipelineCache, spec_hash: u64, kind: PipelineKind) ?PipelineStateEntry {
        const idx = self.lookup.get(.{ .spec_hash = spec_hash, .kind = kind }) orelse return null;
        return self.entries.items[idx];
    }

    /// Computes live status counts and cumulative hit/compile/fallback statistics.
    pub fn stats(self: *const PipelineCache) PipelineCacheStats {
        var out = PipelineCacheStats{
            .total_compiles = self.total_compiles,
            .cache_hits = self.cache_hits,
            .fallback_uses = self.fallback_uses,
        };
        for (self.entries.items) |entry| {
            switch (entry.status) {
                .queued => out.queued_count += 1,
                .creating => out.creating_count += 1,
                .ready => out.ready_count += 1,
                .failed => out.failed_count += 1,
            }
        }
        return out;
    }

    fn takeEnqueueSeq(self: *PipelineCache) u64 {
        const seq = self.next_enqueue_seq;
        self.next_enqueue_seq += 1;
        return seq;
    }

    fn selectNextQueuedIndex(self: *const PipelineCache) ?usize {
        var best_idx: ?usize = null;
        for (self.entries.items, 0..) |entry, i| {
            if (entry.status != .queued) continue;
            if (best_idx) |cur_idx| {
                const cur = self.entries.items[cur_idx];
                if (entry.priority > cur.priority or
                    (entry.priority == cur.priority and entry.enqueue_seq < cur.enqueue_seq))
                {
                    best_idx = i;
                }
            } else {
                best_idx = i;
            }
        }
        return best_idx;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

const MockCompiler = struct {
    next_handle: u64 = 100,
    compiled_hashes: std.ArrayListUnmanaged(u64) = .empty,
    compiled_revisions: std.ArrayListUnmanaged(u32) = .empty,
    fail_spec_hash: ?u64 = null,
    allocator: std.mem.Allocator,

    fn deinit(self: *MockCompiler) void {
        self.compiled_hashes.deinit(self.allocator);
        self.compiled_revisions.deinit(self.allocator);
    }

    fn compile(raw: *anyopaque, key: PipelineCacheKey) anyerror!u64 {
        const self: *MockCompiler = @ptrCast(@alignCast(raw));
        if (self.fail_spec_hash) |bad| {
            if (bad == key.spec_hash) return error.ShaderCompileFailed;
        }
        try self.compiled_hashes.append(self.allocator, key.spec_hash);
        try self.compiled_revisions.append(self.allocator, key.shader_revision);
        const h = self.next_handle;
        self.next_handle += 1;
        return h;
    }
};

const DestroyCounter = struct {
    var count: usize = 0;
    var last_handle: u64 = 0;

    fn reset() void {
        count = 0;
        last_handle = 0;
    }

    fn destroy(handle: u64) void {
        count += 1;
        last_handle = handle;
    }
};

test "PipelineCache deduplicates by spec_hash and kind across all pipeline kinds" {
    var cache = PipelineCache.init(std.testing.allocator, 999);
    defer cache.deinit(null);

    var compiler = MockCompiler{ .allocator = std.testing.allocator };
    defer compiler.deinit();

    const k3d = PipelineCacheKey{ .kind = .render_3d, .spec_hash = 0xAA, .shader_id = 1 };
    const k2d = PipelineCacheKey{ .kind = .render_2d, .spec_hash = 0xAA, .shader_id = 2 };
    const kui = PipelineCacheKey{ .kind = .ui, .spec_hash = 0xBB, .shader_id = 3 };
    const kcomp = PipelineCacheKey{ .kind = .compute, .spec_hash = 0xCC, .shader_id = 4 };

    // Duplicate requests for same (spec_hash, kind) must deduplicate, while different kinds stay distinct.
    try std.testing.expectEqual(@as(?u64, 999), try cache.request(k3d, NORMAL_PRIORITY));
    try std.testing.expectEqual(@as(?u64, 999), try cache.request(k3d, HIGH_PRIORITY));
    try std.testing.expectEqual(@as(?u64, 999), try cache.request(k2d, NORMAL_PRIORITY));
    try std.testing.expectEqual(@as(?u64, 999), try cache.request(kui, NORMAL_PRIORITY));
    try std.testing.expectEqual(@as(?u64, 999), try cache.request(kcomp, NORMAL_PRIORITY));

    const st_before = cache.stats();
    try std.testing.expectEqual(@as(usize, 4), st_before.queued_count);
    try std.testing.expectEqual(@as(u64, 5), st_before.fallback_uses);

    try cache.processQueue(10, &compiler, MockCompiler.compile);
    try std.testing.expectEqual(@as(usize, 4), compiler.compiled_hashes.items.len);

    // Subsequent requests hit ready handles.
    const h3d = try cache.request(k3d, NORMAL_PRIORITY);
    const h2d = try cache.request(k2d, NORMAL_PRIORITY);
    try std.testing.expect(h3d != null and h2d != null);
    try std.testing.expect(h3d.? != h2d.?);
    try std.testing.expectEqual(@as(u64, 2), cache.stats().cache_hits);
}

test "PipelineCache respects priority ordering and per-frame budget" {
    var cache = PipelineCache.init(std.testing.allocator, null);
    defer cache.deinit(null);

    var compiler = MockCompiler{ .allocator = std.testing.allocator };
    defer compiler.deinit();

    const low = PipelineCacheKey{ .kind = .render_3d, .spec_hash = 1, .shader_id = 10 };
    const med = PipelineCacheKey{ .kind = .render_2d, .spec_hash = 2, .shader_id = 20 };
    const high = PipelineCacheKey{ .kind = .ui, .spec_hash = 3, .shader_id = 30 };
    const high_tie = PipelineCacheKey{ .kind = .compute, .spec_hash = 4, .shader_id = 40 };

    _ = try cache.request(low, 10);
    _ = try cache.request(med, 100);
    _ = try cache.request(high, 250);
    _ = try cache.request(high_tie, 250);

    // Budget 2: must compile high (250, first), then high_tie (250, second).
    try cache.processQueue(2, &compiler, MockCompiler.compile);
    try std.testing.expectEqualSlices(u64, &.{ 3, 4 }, compiler.compiled_hashes.items);
    try std.testing.expectEqual(@as(usize, 2), cache.stats().queued_count);
    try std.testing.expectEqual(@as(usize, 2), cache.stats().ready_count);

    // Budget 1: must compile med (100).
    try cache.processQueue(1, &compiler, MockCompiler.compile);
    try std.testing.expectEqualSlices(u64, &.{ 3, 4, 2 }, compiler.compiled_hashes.items);

    // Budget 1: must compile low (10).
    try cache.processQueue(1, &compiler, MockCompiler.compile);
    try std.testing.expectEqualSlices(u64, &.{ 3, 4, 2, 1 }, compiler.compiled_hashes.items);
    try std.testing.expectEqual(@as(usize, 0), cache.stats().queued_count);
}

test "PipelineCache prewarm enqueues at background priority and request upgrades priority" {
    var cache = PipelineCache.init(std.testing.allocator, null);
    defer cache.deinit(null);

    var compiler = MockCompiler{ .allocator = std.testing.allocator };
    defer compiler.deinit();

    const p1 = PipelineCacheKey{ .kind = .render_3d, .spec_hash = 101, .shader_id = 1 };
    const p2 = PipelineCacheKey{ .kind = .render_3d, .spec_hash = 102, .shader_id = 2 };
    try cache.prewarm(&.{ p1, p2 });

    try std.testing.expectEqual(BACKGROUND_PRIORITY, cache.getEntry(101, .render_3d).?.priority);
    try std.testing.expectEqual(BACKGROUND_PRIORITY, cache.getEntry(102, .render_3d).?.priority);

    // Requesting p2 at high priority must upgrade p2 so it compiles before p1.
    _ = try cache.request(p2, HIGH_PRIORITY);
    try std.testing.expectEqual(HIGH_PRIORITY, cache.getEntry(102, .render_3d).?.priority);

    try cache.processQueue(1, &compiler, MockCompiler.compile);
    try std.testing.expectEqualSlices(u64, &.{102}, compiler.compiled_hashes.items);
}

test "PipelineCache preserves last_valid_handle on shader invalidation and compile failure, and retires replaced handles" {
    DestroyCounter.reset();

    var cache = PipelineCache.init(std.testing.allocator, 777);
    defer cache.deinit(DestroyCounter.destroy);

    var compiler = MockCompiler{ .allocator = std.testing.allocator };
    defer compiler.deinit();

    const spec = materials.MaterialSpecializationKey{
        .vertex_shader_id = 50,
        .vertex_revision = 1,
        .fragment_shader_id = 60,
        .fragment_revision = 1,
        .feature_hash = 0x1234,
        .vertex_layout_hash = 0x5678,
        .pipeline = .{},
    };
    const key = PipelineCacheKey.fromMaterialSpecialization(spec, .render_3d);

    cache.setSubmissionSerial(1);
    _ = try cache.request(key, NORMAL_PRIORITY);
    try cache.processQueue(1, &compiler, MockCompiler.compile);

    const h1 = (try cache.request(key, NORMAL_PRIORITY)).?;
    try std.testing.expectEqual(@as(u64, 100), h1);

    // Invalidate shader 60 to revision 2, but make compilation fail.
    cache.setSubmissionSerial(5);
    cache.invalidateShader(60, 2);
    try std.testing.expectEqual(PipelineStatus.queued, cache.getEntry(key.spec_hash, .render_3d).?.status);
    // While queued, request must still return last_valid_handle (100).
    try std.testing.expectEqual(@as(?u64, 100), try cache.request(key, NORMAL_PRIORITY));

    compiler.fail_spec_hash = key.spec_hash;
    try cache.processQueue(1, &compiler, MockCompiler.compile);

    const failed_entry = cache.getEntry(key.spec_hash, .render_3d).?;
    try std.testing.expectEqual(PipelineStatus.failed, failed_entry.status);
    try std.testing.expect(failed_entry.diagnostic != null);
    try std.testing.expectEqualStrings("ShaderCompileFailed", failed_entry.diagnostic.?);
    try std.testing.expectEqual(@as(?u64, 100), failed_entry.last_valid_handle);
    // Failed entry still falls back to last_valid_handle (100), not global fallback (777).
    try std.testing.expectEqual(@as(?u64, 100), try cache.request(key, NORMAL_PRIORITY));

    // Fix shader at revision 3 and re-compile.
    compiler.fail_spec_hash = null;
    cache.invalidateShader(60, 3);
    try cache.processQueue(1, &compiler, MockCompiler.compile);

    const h2 = (try cache.request(key, NORMAL_PRIORITY)).?;
    try std.testing.expectEqual(@as(u64, 101), h2);

    // Old handle 100 was last used at serial 5; collecting at serial 4 must not destroy it.
    cache.collectRetired(4, DestroyCounter.destroy);
    try std.testing.expectEqual(@as(usize, 0), DestroyCounter.count);

    // Collecting at serial 5 destroys old handle 100.
    cache.collectRetired(5, DestroyCounter.destroy);
    try std.testing.expectEqual(@as(usize, 1), DestroyCounter.count);
    try std.testing.expectEqual(@as(u64, 100), DestroyCounter.last_handle);

    const st = cache.stats();
    try std.testing.expectEqual(@as(u64, 3), st.total_compiles);
    try std.testing.expectEqual(@as(u64, 2), st.cache_hits);
    try std.testing.expectEqual(@as(u64, 3), st.fallback_uses);
    try std.testing.expectEqual(@as(usize, 1), st.ready_count);
    try std.testing.expectEqual(@as(usize, 0), st.failed_count);
}

test "forgetHandle removes retired pipelines from lookup" {
    var cache = PipelineCache.init(std.testing.allocator, null);
    defer cache.deinit(null);
    var compiler = MockCompiler{ .allocator = std.testing.allocator };
    defer compiler.deinit();
    const key = PipelineCacheKey{ .spec_hash = 123 };
    _ = try cache.request(key, NORMAL_PRIORITY);
    try cache.processQueue(1, &compiler, MockCompiler.compile);
    const handle = (try cache.request(key, NORMAL_PRIORITY)).?;
    cache.forgetHandle(handle);
    try std.testing.expect((try cache.request(key, NORMAL_PRIORITY)) == null);
    try cache.processQueue(1, &compiler, MockCompiler.compile);
    try std.testing.expect((try cache.request(key, NORMAL_PRIORITY)).? != handle);
}
