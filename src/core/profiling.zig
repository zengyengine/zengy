//! CPU and GPU span recording (`core/profiling`).
//!
//! `Profiler` keeps the spans of the last frames in fixed storage: nested scopes from any thread, scheduler runs
//! reported through `Probe`, and spans measured elsewhere, such as GPU passes. It only observes. It never changes
//! system order or results, and an `App` without a probe pays one null check per system.
//!
//! ```zig
//! const span = engine.profiling.begin(ctx.resources, "ai.replan", "ai");
//! defer span.end();
//! ```
//!
//! Presentation is left to tools. `writeChromeTrace` exports the retained frames in the Trace Event Format that
//! Perfetto (ui.perfetto.dev) and `chrome://tracing` open.

const std = @import("std");
const SpinLock = @import("spin_lock.zig").SpinLock;
const resources_mod = @import("resources.zig");

/// What a `Probe` reports.
pub const ProbeScope = enum {
    /// One `App.tick` or `App.tickFixed`.
    frame,
    /// One run of a stage or of a custom schedule, including the command flush that ends it.
    schedule,
    /// One system callback, on the thread that ran it.
    system,
    /// The command buffer flush at the end of a schedule run.
    commands,
};

/// Observer of the frame loop and scheduler, installed in `Scheduler.probe`. `begin` returns a token that the
/// matching `end` receives. Every `begin` is matched, also when the observed code fails. Calls with the `system`
/// scope arrive concurrently from worker threads when parallel execution is on. `name` is borrowed for the call.
/// A probe must not run or change the scheduler that calls it.
pub const Probe = struct {
    context: *anyopaque,
    begin: *const fn (context: *anyopaque, scope: ProbeScope, name: []const u8) u64,
    end: *const fn (context: *anyopaque, scope: ProbeScope, name: []const u8, token: u64) void,
};

/// Time source of a `Profiler`, in nanoseconds from any fixed origin. It must be monotonic and thread safe.
pub const Clock = struct {
    context: ?*anyopaque = null,
    now: *const fn (context: ?*anyopaque) u64 = systemNow,

    /// The operating system's monotonic clock.
    pub const system: Clock = .{};

    fn systemNow(_: ?*anyopaque) u64 {
        // Reading a clock needs no concurrency support, so the process-wide single-threaded instance is enough.
        const io = std.Io.Threaded.global_single_threaded.io();
        const ns = std.Io.Clock.now(.awake, io).nanoseconds;
        return if (ns > 0) @intCast(ns) else 0;
    }
};

/// Longest span name kept. Longer names are cut.
pub const max_name_bytes: usize = 63;
/// Longest category kept. Longer categories are cut.
pub const max_category_bytes: usize = 15;

/// Length of the longest prefix of `value` that has at most `limit` bytes and does not split a UTF-8 character.
pub fn utf8Prefix(value: []const u8, limit: usize) usize {
    if (value.len <= limit) return value.len;
    var n = limit;
    // A character has at most three continuation bytes. More of them is not UTF-8, so the text is cut anywhere.
    while (n > 0 and limit - n < 4 and value[n] & 0xC0 == 0x80) n -= 1;
    return if (n > 0 and value[n] & 0xC0 != 0x80) n else limit;
}

fn FixedText(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: u8 = 0,

        fn init(value: []const u8) @This() {
            var self: @This() = .{};
            const n = utf8Prefix(value, capacity);
            @memcpy(self.bytes[0..n], value[0..n]);
            self.len = @intCast(n);
            return self;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

/// Timeline a span belongs to.
pub const Track = enum {
    /// Measured on `Clock` by the thread in `SpanRecord.thread_id`.
    cpu,
    /// Measured by the GPU. Only durations and the order inside one frame are meaningful: the start is placed
    /// relative to the frame that received the result, which is a few frames after the GPU did the work.
    gpu,
};

/// One finished span.
pub const SpanRecord = struct {
    name_text: FixedText(max_name_bytes) = .{},
    category_text: FixedText(max_category_bytes) = .{},
    track: Track = .cpu,
    /// Operating system thread id. Zero for GPU spans.
    thread_id: u64 = 0,
    /// Nesting level on its thread, starting at zero.
    depth: u16 = 0,
    start_ns: u64 = 0,
    duration_ns: u64 = 0,

    /// Span name, cut to `max_name_bytes`.
    pub fn name(self: *const SpanRecord) []const u8 {
        return self.name_text.slice();
    }

    /// Span category, cut to `max_category_bytes`.
    pub fn category(self: *const SpanRecord) []const u8 {
        return self.category_text.slice();
    }

    /// Duration in milliseconds.
    pub fn milliseconds(self: *const SpanRecord) f64 {
        return @as(f64, @floatFromInt(self.duration_ns)) / 1_000_000.0;
    }
};

/// One completed frame, copied by `Profiler.copyFrame`. Spans are ordered by completion.
pub const FrameRecord = struct {
    index: u64,
    start_ns: u64,
    duration_ns: u64,
    /// Spans that did not fit in the frame's storage.
    dropped: u32,
    spans: []SpanRecord,

    /// Frees `spans` with the allocator given to `copyFrame`.
    pub fn deinit(self: *FrameRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.spans);
    }
};

/// Accumulated cost of one system, by registered name.
pub const SystemTiming = struct {
    runs: u64 = 0,
    last_ns: u64 = 0,
    max_ns: u64 = 0,
    total_ns: u64 = 0,
    /// Exponential moving average with weight 0.1.
    smoothed_ns: f64 = 0,

    /// Mean run time in nanoseconds.
    pub fn averageNs(self: SystemTiming) f64 {
        return if (self.runs == 0) 0 else @as(f64, @floatFromInt(self.total_ns)) / @as(f64, @floatFromInt(self.runs));
    }
};

/// One entry of `Profiler.systemTimings`. `name` belongs to the returned list.
pub const NamedSystemTiming = struct { name: []const u8, timing: SystemTiming };

/// Owned list returned by `Profiler.systemTimings`, slowest average first.
pub const SystemTimings = struct {
    arena: std.heap.ArenaAllocator,
    entries: []NamedSystemTiming,

    /// Frees the list.
    pub fn deinit(self: *SystemTimings) void {
        self.arena.deinit();
    }
};

/// Storage limits of a `Profiler`, allocated once by `init`.
pub const ProfilerOptions = struct {
    /// Completed frames kept. At least one.
    frames: u32 = 120,
    /// Spans kept per frame. Further spans of that frame are counted in `FrameRecord.dropped`.
    spans_per_frame: u32 = 512,
    clock: Clock = .system,
};

threadlocal var thread_depth: u16 = 0;

/// Records spans into a ring of frames. Spans may begin and end on any thread. The remaining functions are safe to
/// call from any thread too, except `init` and `deinit`. A span that ends after its frame closed is stored in the
/// frame that is open at that moment; without an open frame it is discarded.
pub const Profiler = struct {
    allocator: std.mem.Allocator,
    clock: Clock,
    /// Read with `isEnabled` and changed with `setEnabled`.
    enabled: std.atomic.Value(bool) = .init(true),
    mutex: SpinLock = .{},
    frames: []Frame,
    span_storage: []SpanRecord,
    spans_per_frame: usize,
    /// Ring position of the open frame, or of the next frame when none is open.
    head: usize = 0,
    completed: usize = 0,
    next_index: u64 = 0,
    open: bool = false,
    systems: std.StringHashMapUnmanaged(SystemTiming) = .empty,
    threads: std.AutoArrayHashMapUnmanaged(u64, []u8) = .empty,

    const Frame = struct { index: u64 = 0, start_ns: u64 = 0, duration_ns: u64 = 0, count: usize = 0, dropped: u32 = 0 };

    /// Allocates the frame ring.
    pub fn init(allocator: std.mem.Allocator, options: ProfilerOptions) !Profiler {
        // One extra slot holds the open frame, so `options.frames` completed frames stay readable.
        const slots = @as(usize, @max(options.frames, 1)) + 1;
        const frames = try allocator.alloc(Frame, slots);
        errdefer allocator.free(frames);
        @memset(frames, .{});
        const per_frame: usize = @max(options.spans_per_frame, 1);
        const storage = try allocator.alloc(SpanRecord, try std.math.mul(usize, slots, per_frame));
        return .{ .allocator = allocator, .clock = options.clock, .frames = frames, .span_storage = storage, .spans_per_frame = per_frame };
    }

    /// Frees the ring. No span may be open.
    pub fn deinit(self: *Profiler) void {
        self.allocator.free(self.frames);
        self.allocator.free(self.span_storage);
        self.freeNames();
        self.systems.deinit(self.allocator);
        for (self.threads.values()) |thread_name| self.allocator.free(thread_name);
        self.threads.deinit(self.allocator);
    }

    fn freeNames(self: *Profiler) void {
        var names = self.systems.keyIterator();
        while (names.next()) |key| self.allocator.free(key.*);
    }

    /// Starts or pauses recording. Retained frames are kept while paused.
    pub fn setEnabled(self: *Profiler, enabled: bool) void {
        self.enabled.store(enabled, .monotonic);
    }

    /// Whether spans are being recorded.
    pub fn isEnabled(self: *const Profiler) bool {
        return self.enabled.load(.monotonic);
    }

    /// Current time of the profiler's clock.
    pub fn now(self: *const Profiler) u64 {
        return self.clock.now(self.clock.context);
    }

    /// Opens a frame. An unfinished frame is discarded.
    pub fn beginFrame(self: *Profiler) void {
        if (!self.isEnabled()) return;
        const start = self.now();
        self.mutex.lock();
        defer self.mutex.unlock();
        self.frames[self.head] = .{ .index = self.next_index, .start_ns = start };
        self.open = true;
    }

    /// Completes the open frame and returns its duration, or null when none is open.
    pub fn endFrame(self: *Profiler) ?u64 {
        const stop = self.now();
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.open) return null;
        self.open = false;
        const frame = &self.frames[self.head];
        frame.duration_ns = stop -| frame.start_ns;
        self.head = (self.head + 1) % self.frames.len;
        self.completed = @min(self.completed + 1, self.frames.len - 1);
        self.next_index += 1;
        return frame.duration_ns;
    }

    /// Starts a CPU span on the calling thread. End it on the same thread, in reverse order of the begins.
    /// `name` and `category` must stay valid until then; they are copied when the span ends.
    pub fn beginSpan(self: *Profiler, name: []const u8, category: []const u8) Span {
        if (!self.isEnabled()) return .{};
        thread_depth +|= 1;
        return .{ .profiler = self, .name = name, .category = category, .start_ns = self.now() };
    }

    fn finishSpan(self: *Profiler, name: []const u8, category: []const u8, start_ns: u64) u64 {
        const duration = self.now() -| start_ns;
        thread_depth -|= 1;
        self.append(.{
            .name_text = .init(name),
            .category_text = .init(category),
            .thread_id = currentThreadId(),
            .depth = thread_depth,
            .start_ns = start_ns,
            .duration_ns = duration,
        });
        return duration;
    }

    /// Stores a GPU span measured by a renderer. `offset_ns` is its start relative to the first pass of its GPU
    /// frame. Results usually arrive a few frames late, so they are attached to the frame that is open now.
    pub fn recordGpuSpan(self: *Profiler, name: []const u8, category: []const u8, offset_ns: u64, duration_ns: u64) void {
        if (!self.isEnabled()) return;
        self.append(.{
            .name_text = .init(name),
            .category_text = .init(category),
            .track = .gpu,
            .start_ns = offset_ns,
            .duration_ns = duration_ns,
        });
    }

    fn append(self: *Profiler, record: SpanRecord) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.open) return;
        const frame = &self.frames[self.head];
        if (frame.count >= self.spans_per_frame) {
            frame.dropped +|= 1;
            return;
        }
        const slot = &self.span_storage[self.head * self.spans_per_frame + frame.count];
        slot.* = record;
        // GPU offsets become absolute here, where the receiving frame is known.
        if (record.track == .gpu) slot.start_ns +|= frame.start_ns;
        frame.count += 1;
    }

    /// Gives the calling thread a name in exported traces.
    pub fn nameThread(self: *Profiler, name: []const u8) !void {
        const copy = try self.allocator.dupe(u8, name);
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.threads.getOrPut(self.allocator, currentThreadId()) catch |err| {
            self.allocator.free(copy);
            return err;
        };
        if (entry.found_existing) self.allocator.free(entry.value_ptr.*);
        entry.value_ptr.* = copy;
    }

    /// Number of completed frames that can be read.
    pub fn frameCount(self: *Profiler) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.completed;
    }

    /// Copies a completed frame. `age` 0 is the newest one. Returns null when it is not retained.
    pub fn copyFrame(self: *Profiler, allocator: std.mem.Allocator, age: usize) !?FrameRecord {
        // Allocating outside the lock keeps other threads from spinning on the allocator.
        const buffer = try allocator.alloc(SpanRecord, self.spans_per_frame);
        defer allocator.free(buffer);
        const frame = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (age >= self.completed) return null;
            const slot = (self.head + self.frames.len - 1 - age) % self.frames.len;
            const frame = self.frames[slot];
            @memcpy(buffer[0..frame.count], self.span_storage[slot * self.spans_per_frame ..][0..frame.count]);
            break :blk frame;
        };
        return .{
            .index = frame.index,
            .start_ns = frame.start_ns,
            .duration_ns = frame.duration_ns,
            .dropped = frame.dropped,
            .spans = try allocator.dupe(SpanRecord, buffer[0..frame.count]),
        };
    }

    /// Copies the accumulated timings of every system that ran while recording, slowest average first.
    pub fn systemTimings(self: *Profiler, allocator: std.mem.Allocator) !SystemTimings {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        self.mutex.lock();
        defer self.mutex.unlock();
        const entries = try a.alloc(NamedSystemTiming, self.systems.count());
        var it = self.systems.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) {
            entries[i] = .{ .name = try a.dupe(u8, entry.key_ptr.*), .timing = entry.value_ptr.* };
        }
        std.mem.sort(NamedSystemTiming, entries, {}, slowerFirst);
        return .{ .arena = arena, .entries = entries };
    }

    fn slowerFirst(_: void, a: NamedSystemTiming, b: NamedSystemTiming) bool {
        const left = a.timing.averageNs();
        const right = b.timing.averageNs();
        return if (left != right) left > right else std.mem.lessThan(u8, a.name, b.name);
    }

    /// Timing of one system by registered name.
    pub fn systemTiming(self: *Profiler, name: []const u8) ?SystemTiming {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.systems.get(name);
    }

    /// Drops the retained frames and system timings. An open frame continues.
    pub fn reset(self: *Profiler) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.completed = 0;
        self.freeNames();
        self.systems.clearRetainingCapacity();
    }

    fn accumulateSystem(self: *Profiler, name: []const u8, duration_ns: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const timing = self.systems.getPtr(name) orelse blk: {
            // The scheduler frees system names on removal, so the key is a copy. Losing a timing on allocation
            // failure is preferable to failing the system that was measured.
            const key = self.allocator.dupe(u8, name) catch return;
            self.systems.put(self.allocator, key, .{}) catch {
                self.allocator.free(key);
                return;
            };
            break :blk self.systems.getPtr(name).?;
        };
        const sample: f64 = @floatFromInt(duration_ns);
        timing.smoothed_ns = if (timing.runs == 0) sample else timing.smoothed_ns + (sample - timing.smoothed_ns) * 0.1;
        timing.runs += 1;
        timing.last_ns = duration_ns;
        timing.max_ns = @max(timing.max_ns, duration_ns);
        timing.total_ns +|= duration_ns;
    }

    /// Token of a probe call that was not recorded.
    const skipped: u64 = std.math.maxInt(u64);

    /// Starts the span of a probed scope. `frame` scopes open a profiler frame instead of a span.
    pub fn probeBegin(self: *Profiler, scope: ProbeScope) u64 {
        if (!self.isEnabled()) return skipped;
        if (scope == .frame) {
            self.beginFrame();
            return 0;
        }
        thread_depth +|= 1;
        return self.now();
    }

    /// Ends a scope started with `probeBegin`. Returns the frame duration for a `frame` scope.
    pub fn probeEnd(self: *Profiler, scope: ProbeScope, name: []const u8, token: u64) ?u64 {
        if (token == skipped) return null;
        if (scope == .frame) return self.endFrame();
        const duration = self.finishSpan(name, @tagName(scope), token);
        if (scope == .system) self.accumulateSystem(name, duration);
        return null;
    }

    /// Probe that records every scope into this profiler. The profiler must outlive its installation.
    pub fn probe(self: *Profiler) Probe {
        const Adapter = struct {
            fn begin(context: *anyopaque, scope: ProbeScope, _: []const u8) u64 {
                const profiler: *Profiler = @ptrCast(@alignCast(context));
                return profiler.probeBegin(scope);
            }
            fn end(context: *anyopaque, scope: ProbeScope, name: []const u8, token: u64) void {
                const profiler: *Profiler = @ptrCast(@alignCast(context));
                _ = profiler.probeEnd(scope, name, token);
            }
        };
        return .{ .context = self, .begin = Adapter.begin, .end = Adapter.end };
    }

    /// Writes the newest `max_frames` retained frames, oldest first, as a Trace Event Format JSON object.
    /// CPU spans keep their thread; GPU spans go to a separate "GPU" process, because their clock differs.
    pub fn writeChromeTrace(self: *Profiler, allocator: std.mem.Allocator, writer: *std.Io.Writer, max_frames: usize) !void {
        try writer.writeAll("{\"displayTimeUnit\":\"ms\",\"traceEvents\":[" ++
            "{\"name\":\"process_name\",\"ph\":\"M\",\"pid\":1,\"tid\":0,\"args\":{\"name\":\"CPU\"}}," ++
            "{\"name\":\"process_name\",\"ph\":\"M\",\"pid\":2,\"tid\":0,\"args\":{\"name\":\"GPU\"}}");
        {
            const names = try self.copyThreadNames(allocator);
            defer {
                for (names) |entry| allocator.free(entry.name);
                allocator.free(names);
            }
            for (names) |entry| {
                try writer.print(",{{\"name\":\"thread_name\",\"ph\":\"M\",\"pid\":1,\"tid\":{d},\"args\":{{\"name\":", .{entry.id});
                try std.json.Stringify.encodeJsonString(entry.name, .{}, writer);
                try writer.writeAll("}}");
            }
        }
        var age = @min(max_frames, self.frameCount());
        while (age > 0) {
            age -= 1;
            var frame = (try self.copyFrame(allocator, age)) orelse continue;
            defer frame.deinit(allocator);
            try writer.print(",{{\"name\":\"frame {d}\",\"cat\":\"frame\",\"ph\":\"X\",\"pid\":1,\"tid\":0,\"ts\":{d:.3},\"dur\":{d:.3},\"args\":{{\"dropped_spans\":{d}}}}}", .{
                frame.index, micros(frame.start_ns), micros(frame.duration_ns), frame.dropped,
            });
            for (frame.spans) |*span| {
                try writer.writeAll(",{\"name\":");
                try std.json.Stringify.encodeJsonString(span.name(), .{}, writer);
                try writer.writeAll(",\"cat\":");
                try std.json.Stringify.encodeJsonString(span.category(), .{}, writer);
                try writer.print(",\"ph\":\"X\",\"pid\":{d},\"tid\":{d},\"ts\":{d:.3},\"dur\":{d:.3}}}", .{
                    @as(u8, if (span.track == .cpu) 1 else 2), span.thread_id, micros(span.start_ns), micros(span.duration_ns),
                });
            }
        }
        try writer.writeAll("]}");
    }

    const ThreadName = struct { id: u64, name: []u8 };

    fn copyThreadNames(self: *Profiler, allocator: std.mem.Allocator) ![]ThreadName {
        self.mutex.lock();
        defer self.mutex.unlock();
        const out = try allocator.alloc(ThreadName, self.threads.count());
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |entry| allocator.free(entry.name);
            allocator.free(out);
        }
        for (self.threads.keys(), self.threads.values()) |id, thread_name| {
            out[done] = .{ .id = id, .name = try allocator.dupe(u8, thread_name) };
            done += 1;
        }
        return out;
    }

    fn micros(ns: u64) f64 {
        return @as(f64, @floatFromInt(ns)) / 1000.0;
    }
};

fn currentThreadId() u64 {
    return @intCast(std.Thread.getCurrentId());
}

/// Open CPU span returned by `Profiler.beginSpan` and `begin`. The default value is inert, so instrumented code
/// needs no branch when nothing is recording.
pub const Span = struct {
    profiler: ?*Profiler = null,
    name: []const u8 = "",
    category: []const u8 = "",
    start_ns: u64 = 0,

    /// Ends the span. Call it once.
    pub fn end(self: Span) void {
        const profiler = self.profiler orelse return;
        _ = profiler.finishSpan(self.name, self.category, self.start_ns);
    }
};

/// Starts a span on the application's `Profiler`, or returns an inert span when it has none.
pub fn begin(resources: *resources_mod.ResourceRegistry, name: []const u8, category: []const u8) Span {
    const profiler = resources.get(Profiler) orelse return .{};
    return profiler.beginSpan(name, category);
}
