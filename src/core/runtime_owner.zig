//! Process-wide IDs for dynamically loaded runtime owners.
const std = @import("std");

// Keep runtime IDs separate from fixed module IDs.
var next_id = std.atomic.Value(u64).init(1 << 32);

/// Allocates an owner ID shared by native plugins and script runtimes.
pub fn allocate() u64 {
    const id = next_id.fetchAdd(1, .monotonic);
    if (id == std.math.maxInt(u64)) @panic("Runtime owner IDs exhausted");
    return id;
}
