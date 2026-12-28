//! Compute-shader clustered light assignment.
//!
//! The kernel writes the same cluster entries and light indices as `cluster.buildClustersInto`.
//! A mismatch keeps the CPU grid. The path name is `compute` on success and `cpu_fallback` otherwise.

const std = @import("std");
const graphics = @import("graphics");
const render_3d = @import("render_3d");

const gpu = graphics.gpu;
const cluster = render_3d.cluster;
const pbr = render_3d.pbr;

/// Name recorded when the compute dispatch produced the grid the renderer uploaded.
pub const path_compute = "compute";
/// Name recorded when the CPU grid was kept.
pub const path_cpu_fallback = "cpu_fallback";

pub const wgsl =
    \\struct Params {
    \\    view: mat4x4<f32>,
    \\    proj: mat4x4<f32>,
    \\    counts: vec4<u32>,
    \\    range: vec4<f32>,
    \\}
    \\struct Light {
    \\    position: vec4<f32>,
    \\    range_kind: vec4<f32>,
    \\}
    \\@group(0) @binding(0) var<uniform> params: Params;
    \\@group(0) @binding(1) var<storage, read> lights: array<Light>;
    \\@group(0) @binding(2) var<storage, read_write> entries: array<vec4<u32>>;
    \\@group(0) @binding(3) var<storage, read_write> indices: array<u32>;
    \\@group(0) @binding(4) var<storage, read_write> work: array<vec4<u32>>;
    \\
    \\const CLUSTER_X: u32 = 16u;
    \\const CLUSTER_Y: u32 = 9u;
    \\const CLUSTER_Z: u32 = 24u;
    \\const CLUSTER_COUNT: u32 = 3456u;
    \\const MAX_REFS: u32 = 255u;
    \\const BUDGET: u32 = 65536u;
    \\
    \\fn clusterId(x: u32, y: u32, z: u32) -> u32 {
    \\    return (y * CLUSTER_X + x) * CLUSTER_Z + z;
    \\}
    \\
    \\fn sliceForDepth(depth: f32) -> u32 {
    \\    let zn = max(params.range.x, 0.05);
    \\    let zf = max(params.range.y, zn + 1.0);
    \\    let nz = 24.0;
    \\    let z_scale = nz / log(zf / zn);
    \\    let z_bias = (nz * log(zn)) / log(zf / zn);
    \\    if (depth <= zn) { return 0u; }
    \\    let s = floor(log(depth) * z_scale - z_bias);
    \\    return u32(clamp(s, 0.0, 23.0));
    \\}
    \\
    \\fn boundsOf(light: Light) -> vec4<i32> {
    \\    let vp = (params.view * vec4<f32>(light.position.xyz, 1.0)).xyz;
    \\    let radius = light.range_kind.x;
    \\    let depth = -vp.z;
    \\    let zn = max(params.range.x, 0.05);
    \\    let zf = max(params.range.y, zn + 1.0);
    \\    if (depth + radius < zn || depth - radius > zf) { return vec4<i32>(-1, -1, -1, -1); }
    \\    let z0 = sliceForDepth(max(depth - radius, zn));
    \\    let z1 = sliceForDepth(min(depth + radius, zf));
    \\    if (depth - radius <= zn) {
    \\        return vec4<i32>(0, i32(CLUSTER_X - 1u), 0, i32(CLUSTER_Y - 1u)) ;
    \\    }
    \\    let ortho = abs(params.proj[2][3]) < 0.0001;
    \\    var ndc_cx: f32;
    \\    var ndc_cy: f32;
    \\    var ndc_rx: f32;
    \\    var ndc_ry: f32;
    \\    if (ortho) {
    \\        ndc_cx = vp.x * params.proj[0][0] + params.proj[3][0];
    \\        ndc_cy = vp.y * params.proj[1][1] + params.proj[3][1];
    \\        ndc_rx = radius * abs(params.proj[0][0]);
    \\        ndc_ry = radius * abs(params.proj[1][1]);
    \\    } else {
    \\        let p00 = max(abs(params.proj[0][0]), 0.0001);
    \\        let p11 = max(abs(params.proj[1][1]), 0.0001);
    \\        ndc_cx = (vp.x * p00) / depth;
    \\        ndc_cy = (vp.y * p11) / depth;
    \\        ndc_rx = (radius * p00) / max(depth - radius, 0.05);
    \\        ndc_ry = (radius * p11) / max(depth - radius, 0.05);
    \\    }
    \\    let raw_min_u = (ndc_cx - ndc_rx) * 0.5 + 0.5;
    \\    let raw_max_u = (ndc_cx + ndc_rx) * 0.5 + 0.5;
    \\    let raw_min_v = 0.5 - (ndc_cy + ndc_ry) * 0.5;
    \\    let raw_max_v = 0.5 - (ndc_cy - ndc_ry) * 0.5;
    \\    if (raw_max_u < 0.0 || raw_min_u > 1.0 || raw_max_v < 0.0 || raw_min_v > 1.0) {
    \\        return vec4<i32>(-1, -1, -1, -1);
    \\    }
    \\    let min_u = clamp(raw_min_u, 0.0, 0.9999);
    \\    let max_u = clamp(raw_max_u, 0.0, 0.9999);
    \\    let min_v = clamp(raw_min_v, 0.0, 0.9999);
    \\    let max_v = clamp(raw_max_v, 0.0, 0.9999);
    \\    return vec4<i32>(i32(min_u * 16.0), i32(max_u * 16.0), i32(min_v * 9.0), i32(max_v * 9.0));
    \\}
    \\
    \\fn zBounds(light: Light) -> vec2<u32> {
    \\    let vp = (params.view * vec4<f32>(light.position.xyz, 1.0)).xyz;
    \\    let radius = light.range_kind.x;
    \\    let depth = -vp.z;
    \\    let zn = max(params.range.x, 0.05);
    \\    let zf = max(params.range.y, zn + 1.0);
    \\    return vec2<u32>(sliceForDepth(max(depth - radius, zn)), sliceForDepth(min(depth + radius, zf)));
    \\}
    \\
    \\@compute @workgroup_size(64)
    \\fn countLights(@builtin(global_invocation_id) gid: vec3<u32>) {
    \\    let cid = gid.x;
    \\    if (cid >= CLUSTER_COUNT) { return; }
    \\    let z = cid % CLUSTER_Z;
    \\    let xy = cid / CLUSTER_Z;
    \\    let x = xy % CLUSTER_X;
    \\    let y = xy / CLUSTER_X;
    \\    var p: u32 = 0u;
    \\    var s: u32 = 0u;
    \\    var r: u32 = 0u;
    \\    let total_lights = params.counts.x + params.counts.y + params.counts.z;
    \\    for (var i = 0u; i < total_lights; i++) {
    \\        let light = lights[i];
    \\        let b = boundsOf(light);
    \\        if (b.x < 0) { continue; }
    \\        let zb = zBounds(light);
    \\        if (i32(x) < b.x || i32(x) > b.y || i32(y) < b.z || i32(y) > b.w || z < zb.x || z > zb.y) { continue; }
    \\        let kind = u32(light.range_kind.y);
    \\        if (kind == 0u) { p += 1u; } else if (kind == 1u) { s += 1u; } else { r += 1u; }
    \\    }
    \\    work[cid] = vec4<u32>(min(p, MAX_REFS), min(s, MAX_REFS), min(r, MAX_REFS), 0u);
    \\}
    \\
    \\@compute @workgroup_size(1)
    \\fn layoutClusters() {
    \\    var max_total: u32 = 0u;
    \\    for (var cid = 0u; cid < CLUSTER_COUNT; cid++) {
    \\        let w = work[cid];
    \\        max_total = max(max_total, w.x + w.y + w.z);
    \\    }
    \\    var lo: u32 = 0u;
    \\    var hi: u32 = max_total;
    \\    while (lo < hi) {
    \\        let mid = lo + (hi - lo + 1u) / 2u;
    \\        var sum: u32 = 0u;
    \\        for (var cid = 0u; cid < CLUSTER_COUNT; cid++) {
    \\            let w = work[cid];
    \\            sum += min(w.x + w.y + w.z, mid);
    \\        }
    \\        if (sum <= BUDGET) { lo = mid; } else { hi = mid - 1u; }
    \\    }
    \\    var used: u32 = 0u;
    \\    for (var cid = 0u; cid < CLUSTER_COUNT; cid++) {
    \\        let total = work[cid].x + work[cid].y + work[cid].z;
    \\        let quota = min(total, lo);
    \\        work[cid].w = quota;
    \\        used += quota;
    \\    }
    \\    var leftover = BUDGET - used;
    \\    for (var cid = 0u; cid < CLUSTER_COUNT; cid++) {
    \\        if (leftover == 0u) { break; }
    \\        let total = work[cid].x + work[cid].y + work[cid].z;
    \\        if (total > lo) {
    \\            work[cid].w += 1u;
    \\            leftover -= 1u;
    \\        }
    \\    }
    \\    var cursor: u32 = 0u;
    \\    for (var cid = 0u; cid < CLUSTER_COUNT; cid++) {
    \\        let w = work[cid];
    \\        let pc = min(w.x, w.w);
    \\        let sc = min(w.y, w.w - pc);
    \\        let rc = min(w.z, w.w - pc - sc);
    \\        entries[cid] = vec4<u32>((cursor << 8u) | pc, ((cursor + pc) << 8u) | sc, ((cursor + pc + sc) << 8u) | rc, 0u);
    \\        cursor += pc + sc + rc;
    \\    }
    \\    if (cursor == 0u) { indices[0] = 0u; }
    \\}
    \\
    \\@compute @workgroup_size(64)
    \\fn scatterLights(@builtin(global_invocation_id) gid: vec3<u32>) {
    \\    let cid = gid.x;
    \\    if (cid >= CLUSTER_COUNT) { return; }
    \\    let z = cid % CLUSTER_Z;
    \\    let xy = cid / CLUSTER_Z;
    \\    let x = xy % CLUSTER_X;
    \\    let y = xy / CLUSTER_X;
    \\    let packed = entries[cid];
    \\    let p_off = packed.x >> 8u;
    \\    let p_cap = packed.x & 255u;
    \\    let s_off = packed.y >> 8u;
    \\    let s_cap = packed.y & 255u;
    \\    let r_off = packed.z >> 8u;
    \\    let r_cap = packed.z & 255u;
    \\    var p_n: u32 = 0u;
    \\    var s_n: u32 = 0u;
    \\    var r_n: u32 = 0u;
    \\    let point_count = params.counts.x;
    \\    let spot_count = params.counts.y;
    \\    let rect_count = params.counts.z;
    \\    for (var i = 0u; i < point_count; i++) {
    \\        if (!covers(lights[i], x, y, z)) { continue; }
    \\        if (p_n < p_cap) { indices[p_off + p_n] = i; p_n += 1u; }
    \\    }
    \\    for (var i = 0u; i < spot_count; i++) {
    \\        if (!covers(lights[point_count + i], x, y, z)) { continue; }
    \\        if (s_n < s_cap) { indices[s_off + s_n] = i; s_n += 1u; }
    \\    }
    \\    for (var i = 0u; i < rect_count; i++) {
    \\        if (!covers(lights[point_count + spot_count + i], x, y, z)) { continue; }
    \\        if (r_n < r_cap) { indices[r_off + r_n] = i; r_n += 1u; }
    \\    }
    \\}
    \\
    \\fn covers(light: Light, x: u32, y: u32, z: u32) -> bool {
    \\    let b = boundsOf(light);
    \\    if (b.x < 0) { return false; }
    \\    let zb = zBounds(light);
    \\    return i32(x) >= b.x && i32(x) <= b.y && i32(y) >= b.z && i32(y) <= b.w && z >= zb.x && z <= zb.y;
    \\}
;

const GpuLight = extern struct {
    position: [4]f32,
    range_kind: [4]f32,
};

const Params = extern struct {
    view: [16]f32,
    proj: [16]f32,
    counts: [4]u32,
    range: [4]f32,
};

/// Grid produced by the compute path. The caller frees `entries` and `indices`.
pub const ComputeGrid = struct {
    entries: []cluster.ClusterEntry,
    indices: []u32,
    path: []const u8,
};

/// Runs the compute kernel and reads the grid back. Fails when the device cannot create the pipeline.
pub fn build(
    allocator: std.mem.Allocator,
    device: gpu.GpuDevice,
    view_matrix: [16]f32,
    proj_matrix: [16]f32,
    z_near: f32,
    z_far: f32,
    points: []const pbr.ExtractedPointLight,
    spots: []const pbr.ExtractedSpotLight,
    rects: []const pbr.ExtractedRectLight,
) !ComputeGrid {
    const light_count = points.len + spots.len + rects.len;
    const lights = try allocator.alloc(GpuLight, @max(light_count, 1));
    defer allocator.free(lights);
    var at: usize = 0;
    for (points) |light| {
        lights[at] = .{ .position = .{ light.position[0], light.position[1], light.position[2], 1 }, .range_kind = .{ light.range, 0, 0, 0 } };
        at += 1;
    }
    for (spots) |light| {
        lights[at] = .{ .position = .{ light.position[0], light.position[1], light.position[2], 1 }, .range_kind = .{ light.range, 1, 0, 0 } };
        at += 1;
    }
    for (rects) |light| {
        const bound = light.range + @max(light.half_extents[0], light.half_extents[1]);
        lights[at] = .{ .position = .{ light.position[0], light.position[1], light.position[2], 1 }, .range_kind = .{ bound, 2, 0, 0 } };
        at += 1;
    }
    if (light_count == 0) lights[0] = .{ .position = .{ 0, 0, 0, 1 }, .range_kind = .{ 0, 0, 0, 0 } };

    const params = Params{
        .view = view_matrix,
        .proj = proj_matrix,
        .counts = .{ @intCast(points.len), @intCast(spots.len), @intCast(rects.len), 0 },
        .range = .{ z_near, z_far, 0, 0 },
    };

    const light_bytes = std.mem.sliceAsBytes(lights);
    const entry_bytes = cluster.CLUSTER_COUNT * @sizeOf(cluster.ClusterEntry);
    const index_bytes = @as(usize, cluster.MAX_CLUSTER_INDICES) * @sizeOf(u32);
    const work_bytes = cluster.CLUSTER_COUNT * 16;

    const param_buf = try device.createBuffer(.{ .size = @sizeOf(Params), .usage = .{ .uniform = true, .copy_dst = true } });
    defer device.destroyBuffer(param_buf);
    const light_buf = try device.createBuffer(.{ .size = light_bytes.len, .usage = .{ .storage = true, .copy_dst = true } });
    defer device.destroyBuffer(light_buf);
    const entry_buf = try device.createBuffer(.{ .size = entry_bytes, .usage = .{ .storage = true, .copy_src = true, .copy_dst = true } });
    defer device.destroyBuffer(entry_buf);
    const index_buf = try device.createBuffer(.{ .size = index_bytes, .usage = .{ .storage = true, .copy_src = true, .copy_dst = true } });
    defer device.destroyBuffer(index_buf);
    const work_buf = try device.createBuffer(.{ .size = work_bytes, .usage = .{ .storage = true, .copy_dst = true } });
    defer device.destroyBuffer(work_buf);

    try device.writeBuffer(param_buf, 0, std.mem.asBytes(&params));
    try device.writeBuffer(light_buf, 0, light_bytes);

    const layout = try device.createBindGroupLayout(.{ .entries = &.{
        .{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .uniform, .min_binding_size = @sizeOf(Params) } } },
        .{ .binding = 1, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .read_only_storage, .min_binding_size = 0 } } },
        .{ .binding = 2, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage, .min_binding_size = 0 } } },
        .{ .binding = 3, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage, .min_binding_size = 0 } } },
        .{ .binding = 4, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage, .min_binding_size = 0 } } },
    } });
    defer device.destroyBindGroupLayout(layout);
    const pipeline_layout = try device.createPipelineLayout(.{ .bind_group_layouts = &.{layout} });
    defer device.destroyPipelineLayout(pipeline_layout);
    const shader = try device.createShaderModule(.{ .wgsl = wgsl });
    defer device.destroyShaderModule(shader);
    const count_pipe = try device.createComputePipeline(.{ .layout = pipeline_layout, .shader = shader, .entry = "countLights" });
    defer device.destroyComputePipeline(count_pipe);
    const layout_pipe = try device.createComputePipeline(.{ .layout = pipeline_layout, .shader = shader, .entry = "layoutClusters" });
    defer device.destroyComputePipeline(layout_pipe);
    const scatter_pipe = try device.createComputePipeline(.{ .layout = pipeline_layout, .shader = shader, .entry = "scatterLights" });
    defer device.destroyComputePipeline(scatter_pipe);
    const group = try device.createBindGroup(.{ .layout = layout, .entries = &.{
        .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = param_buf } } },
        .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = light_buf } } },
        .{ .binding = 2, .resource = .{ .buffer = .{ .buffer = entry_buf } } },
        .{ .binding = 3, .resource = .{ .buffer = .{ .buffer = index_buf } } },
        .{ .binding = 4, .resource = .{ .buffer = .{ .buffer = work_buf } } },
    } });
    defer device.destroyBindGroup(group);

    var recorder = gpu.CommandRecorder.init(allocator);
    defer recorder.deinit();
    try recorder.beginComputePass(.{ .label = "cluster count" });
    try recorder.setComputePipeline(count_pipe);
    try recorder.setBindGroup(0, group, &.{});
    try recorder.dispatch((cluster.CLUSTER_COUNT + 63) / 64, 1, 1);
    try recorder.endComputePass();
    try recorder.beginComputePass(.{ .label = "cluster layout" });
    try recorder.setComputePipeline(layout_pipe);
    try recorder.setBindGroup(0, group, &.{});
    try recorder.dispatch(1, 1, 1);
    try recorder.endComputePass();
    try recorder.beginComputePass(.{ .label = "cluster scatter" });
    try recorder.setComputePipeline(scatter_pipe);
    try recorder.setBindGroup(0, group, &.{});
    try recorder.dispatch((cluster.CLUSTER_COUNT + 63) / 64, 1, 1);
    try recorder.endComputePass();
    // Storage buffers are not mappable. Copy them into readback buffers before the submit.
    const entry_read = try device.createBuffer(.{ .size = entry_bytes, .usage = .{ .map_read = true, .copy_dst = true } });
    defer device.destroyBuffer(entry_read);
    const index_read = try device.createBuffer(.{ .size = index_bytes, .usage = .{ .map_read = true, .copy_dst = true } });
    defer device.destroyBuffer(index_read);
    try recorder.copyBufferToBuffer(entry_buf, 0, entry_read, 0, entry_bytes);
    try recorder.copyBufferToBuffer(index_buf, 0, index_read, 0, index_bytes);
    try recorder.finish();
    try device.submit(recorder.slice());

    const entries = try allocator.alloc(cluster.ClusterEntry, cluster.CLUSTER_COUNT);
    errdefer allocator.free(entries);
    try device.readBufferBlocking(entry_read, 0, std.mem.sliceAsBytes(entries));
    var used: usize = 1;
    for (entries) |entry| {
        const end = (entry.rect_packed >> 8) + (entry.rect_packed & 255);
        used = @max(used, end);
    }
    const indices = try allocator.alloc(u32, used);
    errdefer allocator.free(indices);
    try device.readBufferBlocking(index_read, 0, std.mem.sliceAsBytes(indices));
    return .{ .entries = entries, .indices = indices, .path = path_compute };
}
