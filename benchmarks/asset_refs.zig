//! Asset reference workloads (`benchmarks/asset_refs.zig`), run by `zig build run-bench`.
//!
//! One mesh is loaded once through `AssetService.loadTypedFromBytes`. A burst acquires N leases on it with
//! `LeaseTable.acquire(AssetRef(Mesh))`, which normalizes the URI, resolves the cached asset and retains it once per
//! lease, then releases the N leases. N is 1, 100 or 10,000. A sample runs bursts until it has 10,000 acquire/release
//! pairs, so the bursts are 10,000, 100 and 1 per sample.
//!
//! Per burst, the retain count must equal N while the leases are held. After the release loop, the retain count and the
//! live lease count must both be zero, or the run fails with `error.RetainedAfterRelease`. The sample checksum is the sum
//! over bursts of the peak retain count plus the final retain count and live leases, so its expected value is
//! `bursts * N`. The O(1) count reads are inside the timed region, once per burst.

const std = @import("std");
const assets = @import("assets");
const workload = @import("workload.zig");

const Mesh = struct { vertices: u32 };

const mesh_uri = "project://models/bench_house.bin";
const mesh_bytes = "bench-mesh-bytes";
const owner: u64 = 4242;
const pairs_per_sample = 10_000;
const burst_sizes = [_]usize{ 1, 100, 10_000 };

/// Nanoseconds per acquire/release pair and the checksum of one sample.
const Sample = struct { ns_per_op: f64, checksum: u64 };

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "bench/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

fn decodeMesh(_: std.mem.Allocator, bytes: []const u8) anyerror!Mesh {
    return .{ .vertices = @intCast(bytes.len) };
}

fn destroyMesh(_: std.mem.Allocator, _: *Mesh) void {}

/// Runs bursts of `leases_per_burst` acquire/release pairs until `pairs_per_sample` pairs are done.
fn burstSample(allocator: std.mem.Allocator, io: std.Io, leases_per_burst: usize) !Sample {
    const bursts = pairs_per_sample / leases_per_burst;

    var svc = assets.AssetService.init(allocator);
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "bench-raw", .extension = ".bin", .import_fn = rawImport });
    const mesh = try svc.loadTypedFromBytes(Mesh, mesh_uri, mesh_bytes, decodeMesh, destroyMesh);

    var table = assets.LeaseTable.init(allocator);
    defer _ = table.deinit(&svc);
    const leases = try allocator.alloc(assets.AssetLease(Mesh), leases_per_burst);
    defer allocator.free(leases);
    const ref = assets.AssetRef(Mesh).init(mesh_uri);

    var total_ns: f64 = 0;
    var checksum: u64 = 0;
    for (0..bursts) |_| {
        const t0 = std.Io.Clock.now(.awake, io);
        for (leases) |*lease| lease.* = try table.acquire(&svc, owner, ref);
        const peak = svc.refCount(mesh.raw);
        for (leases) |lease| try table.release(&svc, lease);
        const final = svc.refCount(mesh.raw);
        const live = table.liveCount();
        total_ns += workload.nsToF64(workload.elapsedNs(io, t0));

        try workload.expectChecksum("asset peak retain count", peak, leases_per_burst);
        if (final != 0 or live != 0) return error.RetainedAfterRelease;
        checksum +%= @as(u64, peak) + @as(u64, final) + @as(u64, @intCast(live));
    }
    if (mesh.get(&svc) == null) return error.AssetUnloaded;
    try workload.expectChecksum("asset acquire/release", checksum, bursts * leases_per_burst);
    return .{ .ns_per_op = total_ns / pairs_per_sample, .checksum = checksum };
}

/// Prints the asset reference rows.
pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    workload.printSection("19. Asset references: AssetRef acquire/release through LeaseTable (one loaded mesh)");
    inline for (burst_sizes) |leases_per_burst| {
        var ns: [workload.samples]f64 = undefined;
        var checksum: u64 = 0;
        for (0..workload.samples + 1) |sample| {
            const result = try burstSample(allocator, io, leases_per_burst);
            if (sample > 0) ns[sample - 1] = result.ns_per_op;
            checksum = result.checksum;
        }
        const name = comptime std.fmt.comptimePrint("acquire/release, burst of {d}", .{leases_per_burst});
        workload.printRow(workload.summarize(name, pairs_per_sample, 0, &ns, checksum));
    }
    std.debug.print("   retained leases and retain count after each release: 0 (checked on every burst)\n", .{});
}
