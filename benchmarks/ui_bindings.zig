//! Reactive UI binding fan-out benchmark (`benchmarks/ui_bindings.zig`).

const std = @import("std");
const ui_core = @import("ui_core");
const workload = @import("workload.zig");

const ListenerState = struct {
    calls: u64 = 0,
    sum: u64 = 0,
};

fn onBinding(ctx: ?*anyopaque, _: []const u8, value: ui_core.binding.BindingValue) void {
    const state: *ListenerState = @ptrCast(@alignCast(ctx.?));
    state.calls += 1;
    state.sum +%= @intCast(value.int_);
}

const Sample = struct {
    ns_per_update: f64,
    checksum: u64,
};

fn runSample(
    allocator: std.mem.Allocator,
    io: std.Io,
    listeners: usize,
    updates: usize,
    expected_calls: u64,
    expected_sum: u64,
) !Sample {
    var store = ui_core.binding.BindingStore.init(allocator);
    defer store.deinit();
    var state = ListenerState{};
    _ = try store.set("selection", .{ .int_ = 0 });
    for (0..listeners) |index| {
        _ = try store.subscribeWithToken("selection", .{ .index = @intCast(index), .generation = 1 }, onBinding, &state);
    }

    const start = std.Io.Clock.now(.awake, io);
    for (1..updates + 1) |value| {
        try store.setAndNotify("selection", .{ .int_ = @intCast(value) });
    }
    const ns = workload.elapsedNs(io, start);
    if (state.calls != expected_calls or state.sum != expected_sum) return error.BindingFanoutMismatch;
    return .{
        .ns_per_update = workload.nsToF64(ns) / @as(f64, @floatFromInt(updates)),
        .checksum = state.calls ^ state.sum,
    };
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: workload.Options) !void {
    const listeners: usize = if (options.quick) 128 else 10_000;
    const updates: usize = if (options.quick) 8 else 50;
    const expected_calls = @as(u64, @intCast(listeners)) * @as(u64, @intCast(updates));
    const value_sum = @as(u64, @intCast(updates)) * @as(u64, @intCast(updates + 1)) / 2;
    const expected_sum = @as(u64, @intCast(listeners)) * value_sum;
    const expected_checksum = expected_calls ^ expected_sum;
    var ns: [workload.samples]f64 = undefined;
    var checksum: u64 = 0;

    workload.printSection("26. UI bindings: reactive fan-out, change one key across listeners");
    for (0..workload.samples + 1) |sample| {
        const result = try runSample(allocator, io, listeners, updates, expected_calls, expected_sum);
        try workload.expectChecksum("UI binding fan-out", result.checksum, expected_checksum);
        if (sample > 0) ns[sample - 1] = result.ns_per_update;
        checksum = result.checksum;
    }

    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "notify, {d} listeners, {d} updates", .{ listeners, updates });
    workload.printRow(workload.summarize(name, updates, listeners, &ns, checksum));
    std.debug.print("   callback count and accumulated values checked for every sample\n", .{});
}

test "binding fan-out delivers every changed value to every listener" {
    const sample = try runSample(std.testing.allocator, std.testing.io, 2, 3, 6, 12);
    try std.testing.expectEqual(@as(u64, 6 ^ 12), sample.checksum);
    try std.testing.expect(sample.ns_per_update >= 0);
}
