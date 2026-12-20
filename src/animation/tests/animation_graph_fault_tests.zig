//! Animation graph fault injection and invariant sweeps (A10.2).
//!
//! Covers, on CPU only and without threads:
//! - `graph_format.read` under a `FailingAllocator` whose failure index sweeps every allocation of the load. A failed
//!   load returns no asset and leaks nothing, the input bytes stay unchanged, and the same document loads once the
//!   allocator is healthy again.
//! - a seeded fuzz of 500 mutated graph documents of at most 512 bytes. Every call returns an asset or an error,
//!   never panics, and `std.testing.allocator` reports any leak.
//! - a graph with more nodes than `graph.MAX_NODES`, rejected with `GraphTooLarge` at the first node past the limit.

const std = @import("std");
const testing = std.testing;
const animation = @import("animation");

const builtins = animation.graph_builtins;
const format = animation.graph_format;
const graph = animation.graph;

/// Canonical text of a constant pose feeding the output node. It reads cleanly, so every mutation starts from a valid document.
const seed_text =
    \\zengy-animation-graph 2
    \\revision 1
    \\node pose builtin.constant_pose
    \\pin out out pose
    \\param value pose 3f800000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node result builtin.output
    \\pin in in pose
    \\edge pose out result in
    \\output result
    \\end
    \\
;

/// Upper bound on every mutated document in the fuzzer. The seed is about 300 bytes, so one mutation fits easily.
const max_fuzz_text = 512;
/// Number of graph documents the fuzzer reads in this root (the A10.2 budget is 2000 across the three fuzzers).
const graph_fuzz_iterations = 500;

fn builtinRegistry() !animation.NodeRegistry {
    var registry = animation.NodeRegistry.init(testing.allocator);
    errdefer registry.deinit();
    try builtins.registerBuiltins(&registry);
    return registry;
}

test "graph load fails cleanly at any allocation, leaks nothing and succeeds on retry" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    const input = try testing.allocator.dupe(u8, seed_text);
    defer testing.allocator.free(input);

    var completed = false;
    var fail_at: usize = 0;
    while (fail_at < 256 and !completed) : (fail_at += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        if (format.read(failing.allocator(), &registry, input, null)) |loaded| {
            var asset = loaded;
            defer asset.deinit();
            completed = true;
            try testing.expectEqualStrings("result", asset.output);
        } else |err| {
            // A failing allocation does not advance `alloc_index`, so the induced failure repeats until the index is cleared.
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqualStrings(seed_text, input);
            // The failure was one-shot, so the same document loads now on the same allocator.
            var retry = try format.read(failing.allocator(), &registry, input, null);
            defer retry.deinit();
            try testing.expectEqualStrings("result", retry.output);
        }
    }
    try testing.expect(completed);
}

/// Inserts `bytes` at `at`, shifting the tail. Returns false, leaving the document unchanged, when it would not fit.
fn insertBytes(out: *[max_fuzz_text]u8, len: *usize, at: usize, bytes: []const u8) bool {
    if (len.* + bytes.len > out.len) return false;
    std.mem.copyBackwards(u8, out[at + bytes.len .. len.* + bytes.len], out[at..len.*]);
    @memcpy(out[at .. at + bytes.len], bytes);
    len.* += bytes.len;
    return true;
}

/// Applies one seeded edit to a copy of `seed` in `out` and returns the mutated document.
fn mutateGraph(random: std.Random, out: *[max_fuzz_text]u8, seed: []const u8) []const u8 {
    const fragments = [_][]const u8{ "node ", " param ", "edge ", " out ", "end\n", "output ", "revision ", "ffffffff", "99999999999", "\n", "builtin.blend", "scalar ", "pose ", "target ", "clip " };
    var len = seed.len;
    @memcpy(out[0..len], seed);
    switch (random.uintLessThan(u8, 5)) {
        0 => for (0..1 + random.uintLessThan(u8, 4)) |_| {
            out[random.uintLessThan(usize, len)] = random.int(u8);
        },
        1 => len = random.uintLessThan(usize, len + 1),
        2 => {
            const at = random.uintLessThan(usize, len);
            const count = 1 + random.uintLessThan(usize, len - at);
            std.mem.copyForwards(u8, out[at .. len - count], out[at + count .. len]);
            len -= count;
        },
        3 => _ = insertBytes(out, &len, random.uintLessThan(usize, len + 1), fragments[random.uintLessThan(usize, fragments.len)]),
        else => _ = insertBytes(out, &len, random.uintLessThan(usize, len + 1), &.{random.int(u8)}),
    }
    return out[0..len];
}

test "graph reader fuzz: 500 seeded mutations return an asset or an error without panic or leak" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    // The unmutated seed must load, otherwise every mutation below would be rejected for the wrong reason.
    var seed_asset = try format.read(testing.allocator, &registry, seed_text, null);
    seed_asset.deinit();

    var prng = std.Random.DefaultPrng.init(0xFA17_0003);
    const random = prng.random();
    var buffer: [max_fuzz_text]u8 = undefined;
    var accepted: usize = 0;
    var rejected: usize = 0;
    for (0..graph_fuzz_iterations) |_| {
        const document = mutateGraph(random, &buffer, seed_text);
        var diagnostics: format.ReadDiagnostics = .{};
        if (format.read(testing.allocator, &registry, document, &diagnostics)) |loaded| {
            var asset = loaded;
            asset.deinit();
            accepted += 1;
        } else |_| {
            rejected += 1;
        }
    }
    try testing.expectEqual(@as(usize, graph_fuzz_iterations), accepted + rejected);
    try testing.expect(rejected > 0);
}

test "a graph with more nodes than MAX_NODES is rejected with GraphTooLarge" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "zengy-animation-graph 2\nrevision 1\n");
    for (0..graph.MAX_NODES + 1) |i| try text.print(testing.allocator, "node n{d} builtin.output\npin in in pose\n", .{i});
    try text.appendSlice(testing.allocator, "output n0\nend\n");

    var registry = try builtinRegistry();
    defer registry.deinit();
    try testing.expectError(error.GraphTooLarge, format.read(testing.allocator, &registry, text.items, null));
}
