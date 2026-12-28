//! Instance-buffer upload planning.
//!
//! A static payload transmits nothing. A partial change transmits only the instances that differ.
//! A full change transmits the whole list. The byte count is what the backend write actually sends.

const std = @import("std");

/// One contiguous write into the instance buffer.
pub const Span = struct {
    /// Byte offset of the first changed instance.
    offset: usize,
    /// Byte length of the changed run.
    len: usize,
};

/// Plans the writes that turn `previous` into `next`. `stride` is the size of one instance.
/// Returns the spans and the number of bytes those spans transmit. The caller owns `spans`.
/// When the lengths differ, the plan is one span covering `next`.
pub fn plan(allocator: std.mem.Allocator, previous: []const u8, next: []const u8, stride: usize) !struct { spans: []Span, bytes: u64 } {
    if (stride == 0 or next.len % stride != 0) return error.InvalidInstancePayload;
    if (previous.len == next.len and std.mem.eql(u8, previous, next)) {
        return .{ .spans = try allocator.alloc(Span, 0), .bytes = 0 };
    }
    if (previous.len != next.len) {
        const spans = try allocator.alloc(Span, 1);
        spans[0] = .{ .offset = 0, .len = next.len };
        return .{ .spans = spans, .bytes = next.len };
    }
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(allocator);
    var bytes: u64 = 0;
    var index: usize = 0;
    const count = next.len / stride;
    while (index < count) {
        const start = index * stride;
        if (std.mem.eql(u8, previous[start..][0..stride], next[start..][0..stride])) {
            index += 1;
            continue;
        }
        const run_start = index;
        index += 1;
        while (index < count) : (index += 1) {
            const at = index * stride;
            if (std.mem.eql(u8, previous[at..][0..stride], next[at..][0..stride])) break;
        }
        const len = (index - run_start) * stride;
        try spans.append(allocator, .{ .offset = run_start * stride, .len = len });
        bytes += len;
    }
    return .{ .spans = try spans.toOwnedSlice(allocator), .bytes = bytes };
}

test "instance upload transmits nothing, one changed instance, or the whole list" {
    const stride = 16;
    var previous: [48]u8 = @splat(1);
    var same = previous;
    const unchanged = try plan(std.testing.allocator, &previous, &same, stride);
    defer std.testing.allocator.free(unchanged.spans);
    try std.testing.expectEqual(@as(u64, 0), unchanged.bytes);
    try std.testing.expectEqual(@as(usize, 0), unchanged.spans.len);

    var partial = previous;
    partial[16] = 9;
    const moved = try plan(std.testing.allocator, &previous, &partial, stride);
    defer std.testing.allocator.free(moved.spans);
    try std.testing.expectEqual(@as(u64, stride), moved.bytes);
    try std.testing.expectEqual(@as(usize, 1), moved.spans.len);
    try std.testing.expectEqual(@as(usize, 16), moved.spans[0].offset);

    var dynamic = previous;
    @memset(&dynamic, 7);
    const all = try plan(std.testing.allocator, &previous, &dynamic, stride);
    defer std.testing.allocator.free(all.spans);
    try std.testing.expectEqual(@as(u64, dynamic.len), all.bytes);
    try std.testing.expect(all.bytes > moved.bytes);
    try std.testing.expect(moved.bytes > unchanged.bytes);
}
