//! Real-GPU conformance tests for the wgpu implementation of `graphics.gpu.GpuDevice`.
//!
//! These tests open a headless wgpu device and verify results by reading pixels and buffers back from the
//! GPU. They are NOT part of the default `zig build test` (which must run without a GPU): run them with
//! `zig build test-wgpu-gpu -Dwgpu-root=<sdk>`. When no adapter exists the tests are skipped.
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
fn requireGpu() bool {
    const value = getenv("ZENGY_REQUIRE_GPU") orelse return false;
    return value[0] == '1' and value[1] == 0;
}

const std = @import("std");
const graphics = @import("graphics");
const wgpu_gpu = @import("wgpu_gpu");
const gpu = graphics.gpu;
const render_3d = @import("render_3d");
const gpu_culling = render_3d.gpu_culling;
const culling = render_3d.culling_contracts;

/// Headless device plus texture readback, shared by the suites that test shaders directly.
pub const Harness = struct {
    allocator: std.mem.Allocator,
    device: *wgpu_gpu.Device,
    g: gpu.GpuDevice,

    pub fn init(allocator: std.mem.Allocator) !Harness {
        const device = wgpu_gpu.Device.initHeadless(allocator) catch |err| {
            if (requireGpu()) return err;
            return error.SkipZigTest;
        };
        return .{ .allocator = allocator, .device = device, .g = device.gpuDevice() };
    }

    pub fn deinit(self: *Harness) void {
        self.device.deinit();
    }

    /// Copies a texture to a mappable buffer (honoring the 256-byte row pitch) and returns tight rows.
    pub fn readTexture(self: *Harness, texture: gpu.TextureHandle, width: u32, height: u32, bytes_per_texel: u32) ![]u8 {
        const pitch = gpu.alignedBytesPerRow(width * bytes_per_texel);
        const staging = try self.g.createBuffer(.{ .size = @as(u64, pitch) * height, .usage = .{ .map_read = true, .copy_dst = true } });
        defer self.g.destroyBuffer(staging);

        var rec = gpu.CommandRecorder.init(self.allocator);
        defer rec.deinit();
        try rec.copyTextureToBuffer(.{ .texture = texture }, staging, .{ .bytes_per_row = pitch, .rows_per_image = height }, .{ .width = width, .height = height });
        try rec.finish();
        try self.g.submit(rec.slice());

        const raw = try self.allocator.alloc(u8, @as(usize, pitch) * height);
        defer self.allocator.free(raw);
        try self.g.readBufferBlocking(staging, 0, raw);

        const tight = try self.allocator.alloc(u8, @as(usize, width) * bytes_per_texel * height);
        for (0..height) |row| {
            const src = raw[row * pitch ..][0 .. width * bytes_per_texel];
            @memcpy(tight[row * width * bytes_per_texel ..][0 .. width * bytes_per_texel], src);
        }
        return tight;
    }
};

fn pixel(pixels: []const u8, width: u32, x: u32, y: u32) [4]u8 {
    const i = (@as(usize, y) * width + x) * 4;
    return .{ pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3] };
}

test "cancelled readback is idempotent and permits reuse" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();
    // Queue writes only reach a buffer when work is submitted, so the data travels through a copy.
    const source_buffer = try h.g.createBuffer(.{ .size = 16, .usage = .{ .copy_src = true, .copy_dst = true } });
    defer h.g.destroyBuffer(source_buffer);
    const buffer = try h.g.createBuffer(.{ .size = 16, .usage = .{ .map_read = true, .copy_dst = true } });
    defer h.g.destroyBuffer(buffer);
    const source: [16]u8 = @splat(7);
    try h.g.writeBuffer(source_buffer, 0, &source);
    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.copyBufferToBuffer(source_buffer, 0, buffer, 0, 16);
    try h.g.submit(rec.slice());

    const ticket = try h.g.beginReadback(buffer, 0, 16);
    h.g.cancelReadback(ticket);
    h.g.cancelReadback(ticket);
    var result: [16]u8 = undefined;
    try std.testing.expectError(error.InvalidHandle, h.g.pollReadback(ticket, &result));
    try h.g.readBufferBlocking(buffer, 0, &result);
    try std.testing.expectEqualSlices(u8, &source, &result);
}

test "device shutdown cancels an unconsumed readback" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();
    const buffer = try h.g.createBuffer(.{ .size = 16, .usage = .{ .map_read = true, .copy_dst = true } });
    _ = try h.g.beginReadback(buffer, 0, 16);
}

test "capabilities are detected from the real adapter" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();
    const caps = h.g.capabilities();

    std.debug.print("\n[gpu] adapter='{s}' backend={s} type={s} timestamps={} ray_query={} accel={}\n", .{
        caps.info.name(),
        @tagName(caps.info.backend),
        @tagName(caps.info.adapter_type),
        caps.features.timestamp_query,
        caps.features.ray_query,
        caps.acceleration_structures,
    });
    try std.testing.expect(caps.info.name().len > 0);
    try std.testing.expect(caps.info.backend != .unknown);
    try std.testing.expect(caps.limits.max_texture_dimension_2d >= 2048);
    try std.testing.expect(caps.limits.max_bind_groups >= 4);
    try std.testing.expect(caps.limits.max_buffer_size >= 256 * 1024 * 1024);
    try std.testing.expect(caps.supportsCompute());
    // The pinned wgpu-native has no BLAS/TLAS API: never advertise it.
    try std.testing.expect(!caps.acceleration_structures);
}

test "buffer write and blocking readback round trip" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    const source = try h.g.createBuffer(.{ .size = 256, .usage = .{ .copy_src = true, .copy_dst = true } });
    const staging = try h.g.createBuffer(.{ .size = 256, .usage = .{ .map_read = true, .copy_dst = true } });

    var data: [256]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast((i * 7 + 3) & 0xff);
    try h.g.writeBuffer(source, 0, &data);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.copyBufferToBuffer(source, 0, staging, 0, 256);
    try h.g.submit(rec.slice());

    var out: [256]u8 = undefined;
    try h.g.readBufferBlocking(staging, 0, &out);
    try std.testing.expectEqualSlices(u8, &data, &out);

    // Stale handles fail cleanly instead of touching freed native memory.
    h.g.destroyBuffer(source);
    try std.testing.expectError(error.InvalidHandle, h.g.writeBuffer(source, 0, &data));
    h.g.destroyBuffer(source); // double destroy is a no-op
    h.g.destroyBuffer(staging);
}

test "resource usage follows creation and destruction" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();
    const before = h.g.resourceUsage().?;
    const buffer = try h.g.createBuffer(.{ .size = 256, .usage = .{ .copy_dst = true } });
    const texture = try h.g.createTexture(.{ .width = 8, .height = 4, .mip_levels = 2, .format = .rgba8_unorm, .usage = .{ .texture_binding = true } });
    const during = h.g.resourceUsage().?;
    try std.testing.expectEqual(before.buffers + 1, during.buffers);
    try std.testing.expectEqual(before.buffer_bytes + 256, during.buffer_bytes);
    try std.testing.expectEqual(before.textures + 1, during.textures);
    try std.testing.expectEqual(before.texture_bytes + (8 * 4 + 4 * 2) * 4, during.texture_bytes);
    h.g.destroyBuffer(buffer);
    h.g.destroyTexture(texture);
    try std.testing.expectEqual(before, h.g.resourceUsage().?);
}

test "asynchronous readback reports pending then completes" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    const buffer = try h.g.createBuffer(.{ .size = 64, .usage = .{ .map_read = true, .copy_dst = true } });
    defer h.g.destroyBuffer(buffer);

    const ticket = try h.g.beginReadback(buffer, 0, 64);
    var out: [64]u8 = undefined;
    var attempts: u32 = 0;
    while (!try h.g.pollReadback(ticket, &out)) : (attempts += 1) {
        try std.testing.expect(attempts < 100_000);
        h.g.poll(false);
    }
    // A completed ticket is consumed.
    try std.testing.expectError(error.InvalidHandle, h.g.pollReadback(ticket, &out));
}

test "buffer validation rejects bad requests without failing the device" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    try std.testing.expectError(error.InvalidDescriptor, h.g.createBuffer(.{ .size = 0, .usage = .{ .copy_dst = true } }));
    try std.testing.expectError(error.MissingUsage, h.g.createBuffer(.{ .size = 16, .usage = .{} }));

    const buffer = try h.g.createBuffer(.{ .size = 16, .usage = .{ .copy_dst = true } });
    defer h.g.destroyBuffer(buffer);
    try std.testing.expectError(error.Unaligned, h.g.writeBuffer(buffer, 1, &[_]u8{ 1, 2, 3, 4 }));
    try std.testing.expectError(error.OutOfBounds, h.g.writeBuffer(buffer, 8, &@as([16]u8, @splat(0))));

    const no_dst = try h.g.createBuffer(.{ .size = 16, .usage = .{ .copy_src = true } });
    defer h.g.destroyBuffer(no_dst);
    try std.testing.expectError(error.MissingUsage, h.g.writeBuffer(no_dst, 0, &[_]u8{ 1, 2, 3, 4 }));
}

test "invalid WGSL is reported as a validation error and the device stays usable" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    try std.testing.expectError(error.GpuValidation, h.g.createShaderModule(.{ .wgsl = "this is not wgsl" }));
    try std.testing.expect(h.device.lastError().len > 0);

    // The device must still work after a recoverable validation error.
    const buffer = try h.g.createBuffer(.{ .size = 16, .usage = .{ .copy_dst = true } });
    h.g.destroyBuffer(buffer);
}

const compute_wgsl =
    \\@group(0) @binding(0) var<storage, read_write> data: array<u32>;
    \\@compute @workgroup_size(64)
    \\fn cs_main(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    if (id.x < arrayLength(&data)) { data[id.x] = id.x * 2u + 1u; }
    \\}
;

test "compute dispatch writes a storage buffer" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    const count: u32 = 200; // not a multiple of the workgroup size: exercises the bounds check
    const bytes: u64 = @as(u64, count) * 4;
    const storage = try h.g.createBuffer(.{ .size = bytes, .usage = .{ .storage = true, .copy_src = true } });
    defer h.g.destroyBuffer(storage);
    const staging = try h.g.createBuffer(.{ .size = bytes, .usage = .{ .map_read = true, .copy_dst = true } });
    defer h.g.destroyBuffer(staging);

    const layout = try h.g.createBindGroupLayout(.{ .entries = &.{.{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage } } }} });
    defer h.g.destroyBindGroupLayout(layout);
    const pipeline_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{layout} });
    defer h.g.destroyPipelineLayout(pipeline_layout);
    const shader = try h.g.createShaderModule(.{ .wgsl = compute_wgsl });
    defer h.g.destroyShaderModule(shader);
    const pipeline = try h.g.createComputePipeline(.{ .layout = pipeline_layout, .shader = shader });
    defer h.g.destroyComputePipeline(pipeline);
    const group = try h.g.createBindGroup(.{ .layout = layout, .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = storage } } }} });
    defer h.g.destroyBindGroup(group);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginComputePass(.{ .label = "fill" });
    try rec.setComputePipeline(pipeline);
    try rec.setBindGroup(0, group, &.{});
    try rec.dispatch((count + 63) / 64, 1, 1);
    try rec.endComputePass();
    try rec.copyBufferToBuffer(storage, 0, staging, 0, bytes);
    try rec.finish();
    try h.g.submit(rec.slice());

    var out: [200]u32 = undefined;
    try h.g.readBufferBlocking(staging, 0, std.mem.sliceAsBytes(&out));
    for (out, 0..) |value, i| try std.testing.expectEqual(@as(u32, @intCast(i)) * 2 + 1, value);
}

const indirect_triangle_wgsl =
    \\@vertex fn vs_main(@builtin(vertex_index) vertex: u32) -> @builtin(position) vec4<f32> {
    \\    let positions = array<vec2<f32>, 3>(vec2<f32>(-0.8, -0.8), vec2<f32>(0.8, -0.8), vec2<f32>(0.0, 0.8));
    \\    return vec4<f32>(positions[vertex], 0.0, 1.0);
    \\}
    \\@fragment fn fs_main() -> @location(0) vec4<f32> { return vec4<f32>(0.2, 0.8, 0.4, 1.0); }
;

test "GPU-driven bounded sphere culling writes visible IDs and consumes its indirect draw record" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    const frustum = gpu_culling.FrustumUniform{ .planes = .{
        .{ 1, 0, 0, 1 },  .{ -1, 0, 0, 1 }, .{ 0, 1, 0, 1 },
        .{ 0, -1, 0, 1 }, .{ 0, 0, 1, 1 },  .{ 0, 0, -1, 1 },
    } };
    const spheres = [_]gpu_culling.Sphere{
        .{ .x = 0, .y = 0, .z = 0, .radius = 0.1 },
        .{ .x = 3, .y = 0, .z = 0, .radius = 0.5 },
        .{ .x = -0.5, .y = 0.5, .z = 0, .radius = 0.1 },
        .{ .x = 0, .y = 0, .z = -1.25, .radius = 0.5 },
    };
    const input = try h.g.createBuffer(.{ .size = @sizeOf(@TypeOf(spheres)), .usage = .{ .storage = true, .copy_dst = true } });
    defer h.g.destroyBuffer(input);
    try h.g.writeBuffer(input, 0, std.mem.sliceAsBytes(&spheres));
    const frustum_buffer = try h.g.createBuffer(.{ .size = @sizeOf(gpu_culling.FrustumUniform), .usage = .{ .uniform = true, .copy_dst = true } });
    defer h.g.destroyBuffer(frustum_buffer);
    try h.g.writeBuffer(frustum_buffer, 0, std.mem.asBytes(&frustum));

    const output_size = @sizeOf(gpu_culling.DrawIndirectArgs) + spheres.len * @sizeOf(u32);
    const output = try h.g.createBuffer(.{ .size = output_size, .usage = .{ .storage = true, .indirect = true, .copy_src = true, .copy_dst = true } });
    defer h.g.destroyBuffer(output);
    const initial: [8]u32 = .{ 3, 0, 0, 0, 0, 0, 0, 0 };
    try h.g.writeBuffer(output, 0, std.mem.sliceAsBytes(&initial));
    const staging = try h.g.createBuffer(.{ .size = output_size, .usage = .{ .map_read = true, .copy_dst = true } });
    defer h.g.destroyBuffer(staging);

    const bind_layout = try h.g.createBindGroupLayout(.{ .entries = &.{
        .{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .read_only_storage, .min_binding_size = @sizeOf(@TypeOf(spheres)) } } },
        .{ .binding = 1, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .uniform, .min_binding_size = @sizeOf(gpu_culling.FrustumUniform) } } },
        .{ .binding = 2, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage, .min_binding_size = output_size } } },
    } });
    defer h.g.destroyBindGroupLayout(bind_layout);
    const compute_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{bind_layout} });
    defer h.g.destroyPipelineLayout(compute_layout);
    const compute_shader = try h.g.createShaderModule(.{ .wgsl = gpu_culling.wgsl });
    defer h.g.destroyShaderModule(compute_shader);
    const compute_pipeline = try h.g.createComputePipeline(.{ .layout = compute_layout, .shader = compute_shader });
    defer h.g.destroyComputePipeline(compute_pipeline);
    const group = try h.g.createBindGroup(.{ .layout = bind_layout, .entries = &.{
        .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = input } } },
        .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = frustum_buffer } } },
        .{ .binding = 2, .resource = .{ .buffer = .{ .buffer = output } } },
    } });
    defer h.g.destroyBindGroup(group);

    const target = try h.g.createTexture(.{ .width = 16, .height = 16, .format = .rgba8_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer h.g.destroyTexture(target);
    const view = try h.g.createTextureView(.{ .texture = target });
    defer h.g.destroyTextureView(view);
    const render_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{} });
    defer h.g.destroyPipelineLayout(render_layout);
    const render_shader = try h.g.createShaderModule(.{ .wgsl = indirect_triangle_wgsl });
    defer h.g.destroyShaderModule(render_shader);
    const render_pipeline = try h.g.createRenderPipeline(.{
        .layout = render_layout,
        .shader = render_shader,
        .vertex_entry = "vs_main",
        .fragment_entry = "fs_main",
        .color_targets = &.{.{ .format = .rgba8_unorm }},
    });
    defer h.g.destroyRenderPipeline(render_pipeline);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginComputePass(.{ .label = "gpu-driven sphere cull" });
    try rec.setComputePipeline(compute_pipeline);
    try rec.setBindGroup(0, group, &.{});
    try rec.dispatch(@intCast((spheres.len + 63) / 64), 1, 1);
    try rec.endComputePass();
    try rec.copyBufferToBuffer(output, 0, staging, 0, output_size);
    try rec.beginRenderPass(.{ .color_attachments = &.{.{ .target = .{ .view = view }, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 } }} });
    try rec.setRenderPipeline(render_pipeline);
    try rec.drawIndirect(output, 0);
    try rec.endRenderPass();
    try rec.finish();
    try h.g.submit(rec.slice());

    var gpu_words: [8]u32 = undefined;
    try h.g.readBufferBlocking(staging, 0, std.mem.sliceAsBytes(&gpu_words));
    try std.testing.expectEqual(@as(u32, 3), gpu_words[0]);
    try std.testing.expectEqual(@as(u32, 3), gpu_words[1]);
    var seen: [spheres.len]bool = @splat(false);
    for (gpu_words[4 .. 4 + gpu_words[1]]) |id| {
        try std.testing.expect(id < spheres.len);
        try std.testing.expect(!seen[id]);
        seen[id] = true;
    }
    try std.testing.expectEqual([4]bool{ true, false, true, true }, seen);
    const pixels = try h.readTexture(target, 16, 16, 4);
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(pixel(pixels, 16, 8, 8)[1] > 100);
}

const triangle_wgsl =
    \\struct VsOut { @builtin(position) pos: vec4<f32>, @location(0) color: vec4<f32> };
    \\@vertex fn vs_main(@location(0) pos: vec2<f32>, @location(1) color: vec4<f32>) -> VsOut {
    \\    var out: VsOut;
    \\    out.pos = vec4<f32>(pos, 0.0, 1.0);
    \\    out.color = color;
    \\    return out;
    \\}
    \\@fragment fn fs_main(in: VsOut) -> @location(0) vec4<f32> { return in.color; }
;

test "render pass draws a triangle into an offscreen texture" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    // 100 px wide: 400-byte rows are not 256-aligned, which exercises the padded readback path.
    const width: u32 = 100;
    const height: u32 = 50;
    const target = try h.g.createTexture(.{ .width = width, .height = height, .format = .rgba8_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer h.g.destroyTexture(target);
    const view = try h.g.createTextureView(.{ .texture = target });
    defer h.g.destroyTextureView(view);

    // x, y, r, g, b, a
    const vertices = [_]f32{
        -0.6, -0.6, 0, 1, 0, 1,
        0.6,  -0.6, 0, 1, 0, 1,
        0.0,  0.6,  0, 1, 0, 1,
    };
    const vbo = try h.g.createBuffer(.{ .size = @sizeOf(@TypeOf(vertices)), .usage = .{ .vertex = true, .copy_dst = true } });
    defer h.g.destroyBuffer(vbo);
    try h.g.writeBuffer(vbo, 0, std.mem.sliceAsBytes(&vertices));

    const pipeline_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{} });
    defer h.g.destroyPipelineLayout(pipeline_layout);
    const shader = try h.g.createShaderModule(.{ .wgsl = triangle_wgsl });
    defer h.g.destroyShaderModule(shader);
    const pipeline = try h.g.createRenderPipeline(.{
        .layout = pipeline_layout,
        .shader = shader,
        .vertex_buffers = &.{.{ .stride = 24, .attributes = &.{
            .{ .format = .float32x2, .offset = 0, .shader_location = 0 },
            .{ .format = .float32x4, .offset = 8, .shader_location = 1 },
        } }},
        .color_targets = &.{.{ .format = .rgba8_unorm }},
    });
    defer h.g.destroyRenderPipeline(pipeline);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginRenderPass(.{ .color_attachments = &.{.{ .target = .{ .view = view }, .clear_value = .{ .r = 0, .g = 0, .b = 1, .a = 1 } }} });
    try rec.setRenderPipeline(pipeline);
    try rec.setVertexBuffer(0, vbo, 0, 0);
    try rec.draw(3, 1, 0, 0);
    try rec.endRenderPass();
    try rec.finish();
    try h.g.submit(rec.slice());

    const pixels = try h.readTexture(target, width, height, 4);
    defer std.testing.allocator.free(pixels);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel(pixels, width, 1, 1)); // clear color
    try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, pixel(pixels, width, 50, 25)); // triangle
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel(pixels, width, 98, 1)); // outside the triangle
}

test "indexed indirect draws replay with both index formats" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    const vertices = [_]f32{
        -0.7, -0.7, 0, 1, 0, 1,
        0.7,  -0.7, 0, 1, 0, 1,
        0.0,  0.7,  0, 1, 0, 1,
    };
    const vbo = try h.g.createBuffer(.{ .size = @sizeOf(@TypeOf(vertices)), .usage = .{ .vertex = true, .copy_dst = true } });
    defer h.g.destroyBuffer(vbo);
    try h.g.writeBuffer(vbo, 0, std.mem.sliceAsBytes(&vertices));

    const pipeline_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{} });
    defer h.g.destroyPipelineLayout(pipeline_layout);
    const shader = try h.g.createShaderModule(.{ .wgsl = triangle_wgsl });
    defer h.g.destroyShaderModule(shader);
    const pipeline = try h.g.createRenderPipeline(.{
        .layout = pipeline_layout,
        .shader = shader,
        .vertex_buffers = &.{.{ .stride = 24, .attributes = &.{
            .{ .format = .float32x2, .offset = 0, .shader_location = 0 },
            .{ .format = .float32x4, .offset = 8, .shader_location = 1 },
        } }},
        .color_targets = &.{.{ .format = .rgba8_unorm }},
    });
    defer h.g.destroyRenderPipeline(pipeline);

    inline for (.{ gpu.IndexFormat.uint16, gpu.IndexFormat.uint32 }) |format| {
        const indices16 = [_]u16{ 0, 1, 2, 0 };
        const indices32 = [_]u32{ 0, 1, 2 };
        const index_bytes = if (format == .uint16) std.mem.sliceAsBytes(&indices16) else std.mem.sliceAsBytes(&indices32);
        const index_buffer = try h.g.createBuffer(.{ .size = index_bytes.len, .usage = .{ .index = true, .copy_dst = true } });
        defer h.g.destroyBuffer(index_buffer);
        try h.g.writeBuffer(index_buffer, 0, index_bytes);

        const indirect = try h.g.createBuffer(.{ .size = gpu.draw_indexed_indirect_args_size, .usage = .{ .indirect = true, .copy_dst = true } });
        defer h.g.destroyBuffer(indirect);
        const args = gpu.DrawIndexedIndirectArgs{ .index_count = 3, .instance_count = 1, .first_index = 0, .base_vertex = 0, .first_instance = 0 };
        try h.g.writeBuffer(indirect, 0, std.mem.asBytes(&args));

        const size: u32 = 32;
        const target = try h.g.createTexture(.{ .width = size, .height = size, .format = .rgba8_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
        defer h.g.destroyTexture(target);
        const view = try h.g.createTextureView(.{ .texture = target });
        defer h.g.destroyTextureView(view);

        var rec = gpu.CommandRecorder.init(std.testing.allocator);
        defer rec.deinit();
        try rec.beginRenderPass(.{ .color_attachments = &.{.{ .target = .{ .view = view }, .clear_value = .{ .r = 0, .g = 0, .b = 1, .a = 1 } }} });
        try rec.setRenderPipeline(pipeline);
        try rec.setVertexBuffer(0, vbo, 0, 0);
        try rec.setIndexBuffer(index_buffer, format, 0, 0);
        try rec.drawIndexedIndirect(indirect, 0);
        try rec.endRenderPass();
        try h.g.submit(rec.slice());

        const pixels = try h.readTexture(target, size, size, 4);
        defer std.testing.allocator.free(pixels);
        try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, pixel(pixels, size, size / 2, size / 2));
    }
}

test "indexed indirect replay rejects missing usage and truncated argument ranges" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    const target = try h.g.createTexture(.{ .width = 4, .height = 4, .format = .rgba8_unorm, .usage = .{ .render_attachment = true } });
    defer h.g.destroyTexture(target);
    const view = try h.g.createTextureView(.{ .texture = target });
    defer h.g.destroyTextureView(view);
    const missing_usage = try h.g.createBuffer(.{ .size = gpu.draw_indexed_indirect_args_size, .usage = .{ .copy_dst = true } });
    defer h.g.destroyBuffer(missing_usage);
    const truncated = try h.g.createBuffer(.{ .size = gpu.draw_indexed_indirect_args_size, .usage = .{ .indirect = true } });
    defer h.g.destroyBuffer(truncated);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginRenderPass(.{ .color_attachments = &.{.{ .target = .{ .view = view } }} });
    try rec.drawIndexedIndirect(missing_usage, 0);
    try rec.endRenderPass();
    try std.testing.expectError(error.MissingUsage, h.g.submit(rec.slice()));

    rec.reset();
    try rec.beginRenderPass(.{ .color_attachments = &.{.{ .target = .{ .view = view } }} });
    try rec.drawIndexedIndirect(truncated, 4);
    try rec.endRenderPass();
    try std.testing.expectError(error.OutOfBounds, h.g.submit(rec.slice()));
}

const textured_wgsl =
    \\struct VsOut { @builtin(position) pos: vec4<f32>, @location(0) uv: vec2<f32> };
    \\@vertex fn vs_main(@builtin(vertex_index) i: u32) -> VsOut {
    \\    var p = array<vec2<f32>, 6>(
    \\        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, -1.0), vec2<f32>(-1.0, 1.0),
    \\        vec2<f32>(-1.0, 1.0), vec2<f32>(1.0, -1.0), vec2<f32>(1.0, 1.0));
    \\    var out: VsOut;
    \\    out.pos = vec4<f32>(p[i], 0.0, 1.0);
    \\    out.uv = vec2<f32>((p[i].x + 1.0) * 0.5, 1.0 - (p[i].y + 1.0) * 0.5);
    \\    return out;
    \\}
    \\@group(0) @binding(0) var tex: texture_2d<f32>;
    \\@group(0) @binding(1) var samp: sampler;
    \\@fragment fn fs_main(in: VsOut) -> @location(0) vec4<f32> { return textureSample(tex, samp, in.uv); }
;

test "texture upload, sampler and bind group sample exact texels" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    // 2x2 source texture: red, green / blue, white. Upload with a deliberately padded row pitch.
    const source = try h.g.createTexture(.{ .width = 2, .height = 2, .format = .rgba8_unorm, .usage = .{ .texture_binding = true, .copy_dst = true } });
    defer h.g.destroyTexture(source);
    var texels: [256 + 8]u8 = @splat(0);
    texels[0..8].* = .{ 255, 0, 0, 255, 0, 255, 0, 255 };
    texels[256..][0..8].* = .{ 0, 0, 255, 255, 255, 255, 255, 255 };
    try h.g.writeTexture(.{ .texture = source }, &texels, .{ .bytes_per_row = 256, .rows_per_image = 2 }, .{ .width = 2, .height = 2 });
    const source_view = try h.g.createTextureView(.{ .texture = source });
    defer h.g.destroyTextureView(source_view);
    const sampler = try h.g.createSampler(.{ .mag_filter = .nearest, .min_filter = .nearest, .mipmap_filter = .nearest });
    defer h.g.destroySampler(sampler);

    const layout = try h.g.createBindGroupLayout(.{ .entries = &.{
        .{ .binding = 0, .visibility = .{ .fragment = true }, .kind = .{ .texture = .{} } },
        .{ .binding = 1, .visibility = .{ .fragment = true }, .kind = .{ .sampler = .{} } },
    } });
    defer h.g.destroyBindGroupLayout(layout);
    const group = try h.g.createBindGroup(.{ .layout = layout, .entries = &.{
        .{ .binding = 0, .resource = .{ .texture_view = source_view } },
        .{ .binding = 1, .resource = .{ .sampler = sampler } },
    } });
    defer h.g.destroyBindGroup(group);
    const pipeline_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{layout} });
    defer h.g.destroyPipelineLayout(pipeline_layout);
    const shader = try h.g.createShaderModule(.{ .wgsl = textured_wgsl });
    defer h.g.destroyShaderModule(shader);
    const pipeline = try h.g.createRenderPipeline(.{ .layout = pipeline_layout, .shader = shader, .color_targets = &.{.{ .format = .rgba8_unorm }} });
    defer h.g.destroyRenderPipeline(pipeline);

    const size: u32 = 4;
    const target = try h.g.createTexture(.{ .width = size, .height = size, .format = .rgba8_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer h.g.destroyTexture(target);
    const target_view = try h.g.createTextureView(.{ .texture = target });
    defer h.g.destroyTextureView(target_view);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginRenderPass(.{ .color_attachments = &.{.{ .target = .{ .view = target_view } }} });
    try rec.setRenderPipeline(pipeline);
    try rec.setBindGroup(0, group, &.{});
    try rec.draw(6, 1, 0, 0);
    try rec.endRenderPass();
    try h.g.submit(rec.slice());

    const pixels = try h.readTexture(target, size, size, 4);
    defer std.testing.allocator.free(pixels);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, pixel(pixels, size, 0, 0));
    try std.testing.expectEqual([4]u8{ 0, 255, 0, 255 }, pixel(pixels, size, 3, 0));
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel(pixels, size, 0, 3));
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, pixel(pixels, size, 3, 3));
}

const mip_wgsl =
    \\@group(0) @binding(0) var image: texture_2d<f32>;
    \\@group(0) @binding(1) var<storage, read_write> result: array<vec4<f32>, 2>;
    \\@compute @workgroup_size(1) fn cs_main() {
    \\    result[0] = textureLoad(image, vec2<i32>(5, 6), 0);
    \\    result[1] = textureLoad(image, vec2<i32>(0, 0), 3);
    \\}
;

test "the texture store samples block-compressed textures and their mips" {
    const a = std.testing.allocator;
    var h = try Harness.init(a);
    defer h.deinit();
    var store = graphics.textures.TextureStore.init(a);
    defer store.deinit(h.g);
    var pixels: [8 * 8 * 4]u8 = undefined;
    for (0..64) |i| pixels[i * 4 ..][0..4].* = .{ 200, 100, 50, 255 };

    const shader = try h.g.createShaderModule(.{ .wgsl = mip_wgsl });
    defer h.g.destroyShaderModule(shader);
    const layout = try h.g.createBindGroupLayout(.{ .entries = &.{
        .{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .texture = .{} } },
        .{ .binding = 1, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage } } },
    } });
    defer h.g.destroyBindGroupLayout(layout);
    const pipeline_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{layout} });
    defer h.g.destroyPipelineLayout(pipeline_layout);
    const pipeline = try h.g.createComputePipeline(.{ .layout = pipeline_layout, .shader = shader });
    defer h.g.destroyComputePipeline(pipeline);
    const result = try h.g.createBuffer(.{ .size = 32, .usage = .{ .storage = true, .copy_src = true } });
    defer h.g.destroyBuffer(result);
    const staging = try h.g.createBuffer(.{ .size = 32, .usage = .{ .map_read = true, .copy_dst = true } });
    defer h.g.destroyBuffer(staging);

    // A device without BC gets the same colors from the decompressed copy, so the test holds on every adapter.
    const bc = h.g.capabilities().features.texture_compression_bc;
    for ([_]graphics.texture_data.Encoding{ .bc1, .bc3, .bc7 }) |encoding| {
        var data = try graphics.texture_data.compress(a, 8, 8, &pixels, .{ .usage = .data, .encoding = encoding });
        defer data.deinit(a);
        const id = try store.create(h.g, &data, false);
        const entry = store.get(id).?;
        try std.testing.expectEqual(bc, entry.format.requiredFeature() != null);
        try std.testing.expectEqual(@as(u32, 4), entry.mip_levels);

        const group = try h.g.createBindGroup(.{ .layout = layout, .entries = &.{
            .{ .binding = 0, .resource = .{ .texture_view = entry.view } },
            .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = result } } },
        } });
        defer h.g.destroyBindGroup(group);
        var rec = gpu.CommandRecorder.init(a);
        defer rec.deinit();
        try rec.beginComputePass(.{});
        try rec.setComputePipeline(pipeline);
        try rec.setBindGroup(0, group, &.{});
        try rec.dispatch(1, 1, 1);
        try rec.endComputePass();
        try rec.copyBufferToBuffer(result, 0, staging, 0, 32);
        try rec.finish();
        try h.g.submit(rec.slice());
        var colors: [2][4]f32 = undefined;
        try h.g.readBufferBlocking(staging, 0, std.mem.sliceAsBytes(&colors));
        // BC1 and BC3 store five or six bits per channel.
        for (colors) |color| for ([4]f32{ 200, 100, 50, 255 }, color) |want, got| {
            try std.testing.expectApproxEqAbs(want / 255.0, got, 5.0 / 255.0);
        };
    }
}

/// Runs a compute shader that reads the texture at binding 0 and writes `count` colors to binding 1.
fn readColors(h: *Harness, wgsl: []const u8, dimension: gpu.ViewDimension, view: gpu.TextureViewHandle, count: usize) ![][4]f32 {
    const shader = try h.g.createShaderModule(.{ .wgsl = wgsl });
    defer h.g.destroyShaderModule(shader);
    const layout = try h.g.createBindGroupLayout(.{ .entries = &.{
        .{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .texture = .{ .view_dimension = dimension } } },
        .{ .binding = 1, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage } } },
        .{ .binding = 2, .visibility = .{ .compute = true }, .kind = .{ .sampler = .{ .type = .filtering } } },
    } });
    defer h.g.destroyBindGroupLayout(layout);
    const pipeline_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{layout} });
    defer h.g.destroyPipelineLayout(pipeline_layout);
    const pipeline = try h.g.createComputePipeline(.{ .layout = pipeline_layout, .shader = shader });
    defer h.g.destroyComputePipeline(pipeline);
    const sampler = try h.g.createSampler(.{});
    defer h.g.destroySampler(sampler);
    const size: u64 = count * 16;
    const result = try h.g.createBuffer(.{ .size = size, .usage = .{ .storage = true, .copy_src = true } });
    defer h.g.destroyBuffer(result);
    const staging = try h.g.createBuffer(.{ .size = size, .usage = .{ .map_read = true, .copy_dst = true } });
    defer h.g.destroyBuffer(staging);
    const group = try h.g.createBindGroup(.{ .layout = layout, .entries = &.{
        .{ .binding = 0, .resource = .{ .texture_view = view } },
        .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = result } } },
        .{ .binding = 2, .resource = .{ .sampler = sampler } },
    } });
    defer h.g.destroyBindGroup(group);
    var rec = gpu.CommandRecorder.init(h.allocator);
    defer rec.deinit();
    try rec.beginComputePass(.{});
    try rec.setComputePipeline(pipeline);
    try rec.setBindGroup(0, group, &.{});
    try rec.dispatch(1, 1, 1);
    try rec.endComputePass();
    try rec.copyBufferToBuffer(result, 0, staging, 0, size);
    try rec.finish();
    try h.g.submit(rec.slice());
    const colors = try h.allocator.alloc([4]f32, count);
    errdefer h.allocator.free(colors);
    try h.g.readBufferBlocking(staging, 0, std.mem.sliceAsBytes(colors));
    return colors;
}

const load_all_wgsl =
    \\@group(0) @binding(0) var image: texture_2d<f32>;
    \\@group(0) @binding(1) var<storage, read_write> result: array<vec4<f32>>;
    \\@group(0) @binding(2) var linear: sampler;
    \\@compute @workgroup_size(1) fn cs_main() {
    \\    let size = textureDimensions(image);
    \\    for (var y = 0u; y < size.y; y++) {
    \\        for (var x = 0u; x < size.x; x++) { result[y * size.x + x] = textureLoad(image, vec2<u32>(x, y), 0); }
    \\    }
    \\}
;

test "the CPU decoders give the texels that the device reads from random blocks" {
    const a = std.testing.allocator;
    var h = try Harness.init(a);
    defer h.deinit();
    var random = std.Random.DefaultPrng.init(21);
    const across = 32;
    for (std.enums.values(gpu.TextureFormat)) |format| {
        const decoded = graphics.block_codec.decodedFormat(format) orelse continue;
        // The device returns linear light for sRGB formats, and their blocks are those of the plain format.
        if (format.isSrgb() or !h.g.capabilities().features.supportsTexture(format)) continue;
        const side = format.blockSide() * across;
        const blocks = try a.alloc(u8, @intCast(format.imageByteSize(side, side)));
        defer a.free(blocks);
        random.random().bytes(blocks);
        const texels = try graphics.block_codec.decode(a, format, side, side, blocks);
        defer a.free(texels);

        const texture = try h.g.createTexture(.{ .width = side, .height = side, .format = format, .usage = .{ .texture_binding = true, .copy_dst = true } });
        defer h.g.destroyTexture(texture);
        const view = try h.g.createTextureView(.{ .texture = texture });
        defer h.g.destroyTextureView(view);
        try h.g.writeTexture(.{ .texture = texture }, blocks, .{}, .{ .width = side, .height = side });
        const colors = try readColors(&h, load_all_wgsl, .d2, view, side * side);
        defer a.free(colors);

        var wrong: usize = 0;
        for (colors, 0..) |color, i| for (color, 0..) |got, c| {
            const near = switch (decoded) {
                .rgba16_float => got == @as(f16, @bitCast(std.mem.readInt(u16, texels[i * 8 + c * 2 ..][0..2], .little))),
                // BC1 to BC5 leave the last bits of the mixed colors to the device.
                else => @abs(got * 255 - @as(f32, @floatFromInt(texels[i * 4 + c]))) <= @as(f32, if (format == .bc7_rgba_unorm) 0.01 else 3.0),
            };
            if (!near) wrong += 1;
        };
        errdefer std.debug.print("{s}: {d} channels differ\n", .{ @tagName(format), wrong });
        try std.testing.expectEqual(@as(usize, 0), wrong);
    }
}

test "the texture store uploads arrays, cube maps and volumes with their mips" {
    const a = std.testing.allocator;
    var h = try Harness.init(a);
    defer h.deinit();
    var store = graphics.textures.TextureStore.init(a);
    defer store.deinit(h.g);
    const Case = struct { shape: graphics.texture_data.Shape, view: gpu.ViewDimension, type: []const u8, read: []const u8, images: u32, want: [2]u8 };
    // Image i of level l has the gray l * 100 + i * 10.
    const cases = [_]Case{
        .{ .shape = .d2_array, .view = .d2_array, .type = "texture_2d_array", .read = "array<vec4<f32>, 2>(textureLoad(t, vec2(1), 2, 0), textureLoad(t, vec2(0), 1, 1))", .images = 3, .want = .{ 20, 110 } },
        // -Z is face 5, and +Y face 2.
        .{ .shape = .cube, .view = .cube, .type = "texture_cube", .read = "array<vec4<f32>, 2>(textureSampleLevel(t, s, vec3(0.0, 0.0, -1.0), 0.0), textureSampleLevel(t, s, vec3(0.0, 1.0, 0.0), 1.0))", .images = 6, .want = .{ 50, 120 } },
        .{ .shape = .cube_array, .view = .cube_array, .type = "texture_cube_array", .read = "array<vec4<f32>, 2>(textureSampleLevel(t, s, vec3(0.0, 0.0, -1.0), 1, 0.0), textureSampleLevel(t, s, vec3(0.0, 1.0, 0.0), 0, 1.0))", .images = 12, .want = .{ 110, 120 } },
        .{ .shape = .d3, .view = .d3, .type = "texture_3d", .read = "array<vec4<f32>, 2>(textureLoad(t, vec3(1, 1, 3), 0), textureLoad(t, vec3(0, 0, 1), 1))", .images = 4, .want = .{ 30, 110 } },
    };
    for (cases) |case| for ([_]gpu.TextureFormat{ .rgba8_unorm, .bc7_rgba_unorm }) |format| {
        const volume = case.shape == .d3;
        const size: u32 = 8;
        var data: graphics.texture_data.TextureData = .{
            .format = format,
            .shape = case.shape,
            .width = size,
            .height = size,
            .depth = if (volume) case.images else 1,
            .layers = if (volume) 1 else case.images,
            .level_count = 2,
            .bytes = &.{},
        };
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        for (0..2) |l| {
            const level: u32 = @intCast(l);
            data.offsets[l] = bytes.items.len;
            for (0..data.imageCount(level)) |i| {
                var pixels: [size * size * 4]u8 = @splat(@intCast(l * 100 + i * 10));
                const side = size >> @intCast(l);
                const image = pixels[0 .. side * side * 4];
                if (format == .rgba8_unorm) {
                    try bytes.appendSlice(a, image);
                } else {
                    const blocks = try graphics.block_codec.encode(a, format, side, side, image);
                    defer a.free(blocks);
                    try bytes.appendSlice(a, blocks);
                }
            }
        }
        data.bytes = bytes.items;
        const id = try store.create(h.g, &data, false);
        const entry = store.get(id).?;
        try std.testing.expectEqual(case.shape, entry.shape);
        try std.testing.expectEqual(case.images, entry.layers);
        try std.testing.expect(store.get2d(id) == null);

        const wgsl = try std.fmt.allocPrint(a,
            \\@group(0) @binding(0) var t: {s}<f32>;
            \\@group(0) @binding(1) var<storage, read_write> result: array<vec4<f32>, 2>;
            \\@group(0) @binding(2) var s: sampler;
            \\@compute @workgroup_size(1) fn cs_main() {{ result = {s}; }}
        , .{ case.type, case.read });
        defer a.free(wgsl);
        const colors = try readColors(&h, wgsl, case.view, entry.view, 2);
        defer a.free(colors);
        errdefer std.debug.print("{s} {s}: {any}\n", .{ @tagName(case.shape), @tagName(format), colors });
        for (case.want, colors) |want, got| try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), got[0] * 255, 1.01);
    };
}

const depth_wgsl =
    \\struct VsOut { @builtin(position) pos: vec4<f32>, @location(0) color: vec4<f32> };
    \\@vertex fn vs_main(@location(0) pos: vec3<f32>, @location(1) color: vec4<f32>) -> VsOut {
    \\    var out: VsOut;
    \\    out.pos = vec4<f32>(pos, 1.0);
    \\    out.color = color;
    \\    return out;
    \\}
    \\@fragment fn fs_main(in: VsOut) -> @location(0) vec4<f32> { return in.color; }
;

test "depth attachment resolves overlapping triangles by depth, not draw order" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    const size: u32 = 32;
    const color = try h.g.createTexture(.{ .width = size, .height = size, .format = .rgba8_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer h.g.destroyTexture(color);
    const color_view = try h.g.createTextureView(.{ .texture = color });
    defer h.g.destroyTextureView(color_view);
    const depth = try h.g.createTexture(.{ .width = size, .height = size, .format = .depth32_float, .usage = .{ .render_attachment = true } });
    defer h.g.destroyTexture(depth);
    const depth_view = try h.g.createTextureView(.{ .texture = depth });
    defer h.g.destroyTextureView(depth_view);

    // Two full-screen triangles at different depths. The far (blue) one is drawn LAST yet must lose.
    const near_red = [_]f32{ -1, -1, 0.2, 1, 0, 0, 1, 3, -1, 0.2, 1, 0, 0, 1, -1, 3, 0.2, 1, 0, 0, 1 };
    const far_blue = [_]f32{ -1, -1, 0.8, 0, 0, 1, 1, 3, -1, 0.8, 0, 0, 1, 1, -1, 3, 0.8, 0, 0, 1, 1 };
    const near_buf = try h.g.createBuffer(.{ .size = @sizeOf(@TypeOf(near_red)), .usage = .{ .vertex = true, .copy_dst = true } });
    defer h.g.destroyBuffer(near_buf);
    const far_buf = try h.g.createBuffer(.{ .size = @sizeOf(@TypeOf(far_blue)), .usage = .{ .vertex = true, .copy_dst = true } });
    defer h.g.destroyBuffer(far_buf);
    try h.g.writeBuffer(near_buf, 0, std.mem.sliceAsBytes(&near_red));
    try h.g.writeBuffer(far_buf, 0, std.mem.sliceAsBytes(&far_blue));

    const pipeline_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{} });
    defer h.g.destroyPipelineLayout(pipeline_layout);
    const shader = try h.g.createShaderModule(.{ .wgsl = depth_wgsl });
    defer h.g.destroyShaderModule(shader);
    const pipeline = try h.g.createRenderPipeline(.{
        .layout = pipeline_layout,
        .shader = shader,
        .vertex_buffers = &.{.{ .stride = 28, .attributes = &.{
            .{ .format = .float32x3, .offset = 0, .shader_location = 0 },
            .{ .format = .float32x4, .offset = 12, .shader_location = 1 },
        } }},
        .color_targets = &.{.{ .format = .rgba8_unorm }},
        .depth_stencil = .{ .format = .depth32_float, .depth_compare = .less },
    });
    defer h.g.destroyRenderPipeline(pipeline);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginRenderPass(.{
        .color_attachments = &.{.{ .target = .{ .view = color_view } }},
        .depth = .{ .view = depth_view },
    });
    try rec.setRenderPipeline(pipeline);
    try rec.setVertexBuffer(0, near_buf, 0, 0);
    try rec.draw(3, 1, 0, 0);
    try rec.setVertexBuffer(0, far_buf, 0, 0);
    try rec.draw(3, 1, 0, 0);
    try rec.endRenderPass();
    try h.g.submit(rec.slice());

    const pixels = try h.readTexture(color, size, size, 4);
    defer std.testing.allocator.free(pixels);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, pixel(pixels, size, 16, 16));
}

test "timestamp queries measure a compute pass when the adapter supports them" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();
    if (!h.g.capabilities().features.timestamp_query) {
        // The query set must be rejected, not silently accepted, when the feature is missing.
        try std.testing.expectError(error.FeatureUnsupported, h.g.createQuerySet(.{ .count = 2 }));
        return error.SkipZigTest;
    }

    const set = try h.g.createQuerySet(.{ .count = 2 });
    defer h.g.destroyQuerySet(set);
    const resolve = try h.g.createBuffer(.{ .size = 16, .usage = .{ .query_resolve = true, .copy_src = true } });
    defer h.g.destroyBuffer(resolve);
    const staging = try h.g.createBuffer(.{ .size = 16, .usage = .{ .map_read = true, .copy_dst = true } });
    defer h.g.destroyBuffer(staging);

    const storage = try h.g.createBuffer(.{ .size = 4096, .usage = .{ .storage = true } });
    defer h.g.destroyBuffer(storage);
    const layout = try h.g.createBindGroupLayout(.{ .entries = &.{.{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage } } }} });
    defer h.g.destroyBindGroupLayout(layout);
    const pipeline_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{layout} });
    defer h.g.destroyPipelineLayout(pipeline_layout);
    const shader = try h.g.createShaderModule(.{ .wgsl = compute_wgsl });
    defer h.g.destroyShaderModule(shader);
    const pipeline = try h.g.createComputePipeline(.{ .layout = pipeline_layout, .shader = shader });
    defer h.g.destroyComputePipeline(pipeline);
    const group = try h.g.createBindGroup(.{ .layout = layout, .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = storage } } }} });
    defer h.g.destroyBindGroup(group);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginComputePass(.{ .timestamps = .{ .query_set = set, .begin_index = 0, .end_index = 1 } });
    try rec.setComputePipeline(pipeline);
    try rec.setBindGroup(0, group, &.{});
    try rec.dispatch(16, 1, 1);
    try rec.endComputePass();
    try rec.resolveQuerySet(set, 0, 2, resolve, 0);
    try rec.copyBufferToBuffer(resolve, 0, staging, 0, 16);
    try h.g.submit(rec.slice());

    var ticks: [2]u64 = undefined;
    try h.g.readBufferBlocking(staging, 0, std.mem.sliceAsBytes(&ticks));
    try std.testing.expect(ticks[1] >= ticks[0]);
    try std.testing.expect(h.g.capabilities().timestamp_period_ns > 0);
}

test "recorder rejects a pass that is never closed before submit" {
    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginComputePass(.{});
    try std.testing.expectError(error.PassStillOpen, rec.finish());
}

test "device releases leftover resources on deinit" {
    var h = try Harness.init(std.testing.allocator);
    // Intentionally leak engine handles: deinit must release them natively and the Zig allocator must stay clean.
    _ = try h.g.createBuffer(.{ .size = 64, .usage = .{ .copy_dst = true } });
    _ = try h.g.createTexture(.{ .width = 4, .height = 4, .format = .rgba8_unorm, .usage = .{ .texture_binding = true } });
    _ = try h.g.createSampler(.{});
    h.deinit();
}

test "blocking readback enforces a wall-clock deadline and leaves the device usable" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();
    const source_buffer = try h.g.createBuffer(.{ .size = 16, .usage = .{ .copy_src = true, .copy_dst = true } });
    defer h.g.destroyBuffer(source_buffer);
    const buffer = try h.g.createBuffer(.{ .size = 16, .usage = .{ .map_read = true, .copy_dst = true } });
    defer h.g.destroyBuffer(buffer);
    const source: [16]u8 = @splat(9);
    try h.g.writeBuffer(source_buffer, 0, &source);
    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.copyBufferToBuffer(source_buffer, 0, buffer, 0, 16);
    try h.g.submit(rec.slice());

    // A zero deadline either times out immediately or the mapping was already complete; nothing else is acceptable.
    var result: [16]u8 = undefined;
    h.g.readBufferTimeout(buffer, 0, &result, 0) catch |err| try std.testing.expectEqual(error.ReadbackTimeout, err);

    // The cancelled ticket must not block the buffer: a normal read right after succeeds.
    try h.g.readBufferBlocking(buffer, 0, &result);
    try std.testing.expectEqualSlices(u8, &source, &result);
}

const plan12_cull_wgsl =
    \\struct Candidate {
    \\    bound: vec4<f32>,
    \\    has_bounds: u32,
    \\    pad0: u32,
    \\    pad1: u32,
    \\    pad2: u32,
    \\};
    \\struct Frustum { planes: array<vec4<f32>, 6>, };
    \\struct Output {
    \\    pad0: u32,
    \\    count: atomic<u32>,
    \\    pad1: u32,
    \\    pad2: u32,
    \\    ids: array<u32>,
    \\};
    \\@group(0) @binding(0) var<storage, read> candidates: array<Candidate>;
    \\@group(0) @binding(1) var<uniform> frustum: Frustum;
    \\@group(0) @binding(2) var<storage, read_write> output: Output;
    \\fn visible(candidate: Candidate) -> bool {
    \\    if (candidate.has_bounds == 0u) { return true; }
    \\    for (var plane_id = 0u; plane_id < 6u; plane_id += 1u) {
    \\        let plane = frustum.planes[plane_id];
    \\        let dist = dot(plane.xyz, candidate.bound.xyz) + plane.w;
    \\        if (dist < -candidate.bound.w) { return false; }
    \\    }
    \\    return true;
    \\}
    \\@compute @workgroup_size(64)
    \\fn cs_main(@builtin(global_invocation_id) invocation: vec3<u32>) {
    \\    let index = invocation.x;
    \\    if (index >= arrayLength(&candidates)) { return; }
    \\    if (!visible(candidates[index])) { return; }
    \\    let slot = atomicAdd(&output.count, 1u);
    \\    output.ids[slot] = index;
    \\}
;

const Plan12CandidateGpu = extern struct {
    bound: [4]f32,
    has_bounds: u32,
    pad0: u32 = 0,
    pad1: u32 = 0,
    pad2: u32 = 0,
};

fn plan12CpuVisible(buf: *const culling.CameraCullingBuffer, out: *std.ArrayList(u32)) !void {
    out.clearRetainingCapacity();
    for (buf.visible_draw_ids.items) |index| try out.append(std.testing.allocator, index);
    for (buf.transparent_draws.items) |draw| try out.append(std.testing.allocator, draw.candidate_index);
    for (buf.cpu_fallback_draws.items) |index| try out.append(std.testing.allocator, index);
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
}

test "plan 12: GPU visible set matches the CPU oracle for static, skinned, and mixed materials" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();

    const planes = [6][4]f32{
        .{ 1, 0, 0, 8 },
        .{ -1, 0, 0, 8 },
        .{ 0, 1, 0, 8 },
        .{ 0, -1, 0, 8 },
        .{ 0, 0, 1, 8 },
        .{ 0, 0, -1, 8 },
    };
    var buf = culling.CameraCullingBuffer.init(std.testing.allocator, 12);
    defer buf.deinit();
    buf.resetForFrame(1, planes);

    const caps = culling.AdapterCullingCapabilities{
        .compute_shaders = true,
        .indirect_draw = true,
        .indirect_first_instance = true,
        .max_storage_buffer_binding_size = 1024 * 1024,
    };
    const config = culling.CullingConfig{ .enabled = true, .allow_skinned_gpu_culling = true };
    const specs = [_]struct {
        entity: u64,
        center: [3]f32,
        radius: f32,
        has_bounds: bool,
        alpha: render_3d.pbr.AlphaMode,
        skin: culling.SkinningMode,
        custom: bool,
        mesh: u64,
    }{
        .{ .entity = 1, .center = .{ 0, 0, 0 }, .radius = 0.6, .has_bounds = true, .alpha = .opaque_, .skin = .none, .custom = false, .mesh = 10 },
        .{ .entity = 2, .center = .{ 40, 0, 0 }, .radius = 0.6, .has_bounds = true, .alpha = .opaque_, .skin = .none, .custom = false, .mesh = 10 },
        .{ .entity = 3, .center = .{ 1.2, 0, 0 }, .radius = 0.7, .has_bounds = true, .alpha = .opaque_, .skin = .skinned_static_bounds, .custom = false, .mesh = 11 },
        .{ .entity = 4, .center = .{ -1.2, 0, 0 }, .radius = 0.7, .has_bounds = true, .alpha = .opaque_, .skin = .skinned_animated_bounds, .custom = false, .mesh = 12 },
        .{ .entity = 5, .center = .{ 0, 1.1, 0 }, .radius = 0.5, .has_bounds = true, .alpha = .mask, .skin = .none, .custom = false, .mesh = 13 },
        .{ .entity = 6, .center = .{ 0, 0, 1.4 }, .radius = 0.5, .has_bounds = true, .alpha = .blend, .skin = .none, .custom = false, .mesh = 14 },
        .{ .entity = 7, .center = .{ 0, 30, 0 }, .radius = 0.5, .has_bounds = true, .alpha = .blend, .skin = .none, .custom = false, .mesh = 14 },
        .{ .entity = 8, .center = .{ 0, -1.1, 0 }, .radius = 0.5, .has_bounds = true, .alpha = .opaque_, .skin = .none, .custom = true, .mesh = 15 },
        .{ .entity = 9, .center = .{ 0.4, 0.4, -1.0 }, .radius = 0.4, .has_bounds = true, .alpha = .opaque_, .skin = .none, .custom = false, .mesh = 16 },
        .{ .entity = 10, .center = .{ 0, 0, 0 }, .radius = 0, .has_bounds = false, .alpha = .opaque_, .skin = .none, .custom = false, .mesh = 17 },
    };

    var gpu_candidates: [specs.len]Plan12CandidateGpu = undefined;
    for (specs, 0..) |spec, i| {
        const routing = culling.classifyDrawRouting(config, .{
            .alpha_mode = spec.alpha,
            .skinning_mode = spec.skin,
            .has_bounds = spec.has_bounds,
            .is_custom_material = spec.custom,
        });
        _ = try buf.addCandidate(.{
            .stable_id = .{ .camera_key = 12, .entity_key = spec.entity },
            .world_bound_center = spec.center,
            .world_bound_radius = spec.radius,
            .has_bounds = spec.has_bounds,
            .mesh_range = .{ .index_count = 3 },
            .batch_key = .{
                .mesh_asset = spec.mesh,
                .alpha_mode = spec.alpha,
                .skinning_mode = spec.skin,
                .material_type_id = if (spec.custom) 9 else 0,
            },
            .routing = routing,
            .alpha_mode = spec.alpha,
            .camera_distance_sq = spec.center[0] * spec.center[0] + spec.center[1] * spec.center[1] + spec.center[2] * spec.center[2],
        });
        gpu_candidates[i] = .{
            .bound = .{ spec.center[0], spec.center[1], spec.center[2], spec.radius },
            .has_bounds = @intFromBool(spec.has_bounds),
        };
    }
    try buf.buildPlan(config, caps);
    try std.testing.expectEqual(culling.CullingExecutionMode.gpu_indirect_first_instance, buf.execution_mode);
    // Production recording stays on the CPU path until a later accepted match.
    try std.testing.expectEqual(culling.CullingExecutionMode.cpu_fallback, buf.effective_execution_mode);
    try std.testing.expectEqual(culling.FallbackReason.recorder_uses_cpu_draws, buf.effective_fallback_reason);
    try std.testing.expect(buf.culled_camera_count >= 2);
    try std.testing.expect(buf.transparent_draws.items.len >= 1);
    try std.testing.expect(buf.cpu_fallback_draws.items.len >= 1);

    var cpu_visible: std.ArrayList(u32) = .empty;
    defer cpu_visible.deinit(std.testing.allocator);
    try plan12CpuVisible(&buf, &cpu_visible);
    try std.testing.expect(cpu_visible.items.len >= 6);
    try std.testing.expect(cpu_visible.items.len < specs.len);

    const input = try h.g.createBuffer(.{ .size = @sizeOf(@TypeOf(gpu_candidates)), .usage = .{ .storage = true, .copy_dst = true } });
    defer h.g.destroyBuffer(input);
    try h.g.writeBuffer(input, 0, std.mem.asBytes(&gpu_candidates));
    var frustum_uniform: gpu_culling.FrustumUniform = undefined;
    for (planes, 0..) |plane, i| frustum_uniform.planes[i] = plane;
    const frustum_buffer = try h.g.createBuffer(.{ .size = @sizeOf(gpu_culling.FrustumUniform), .usage = .{ .uniform = true, .copy_dst = true } });
    defer h.g.destroyBuffer(frustum_buffer);
    try h.g.writeBuffer(frustum_buffer, 0, std.mem.asBytes(&frustum_uniform));

    const output_size = 16 + specs.len * @sizeOf(u32);
    const output = try h.g.createBuffer(.{ .size = output_size, .usage = .{ .storage = true, .copy_src = true, .copy_dst = true } });
    defer h.g.destroyBuffer(output);
    const zero: [4]u32 = .{ 0, 0, 0, 0 };
    try h.g.writeBuffer(output, 0, std.mem.sliceAsBytes(&zero));
    const staging = try h.g.createBuffer(.{ .size = output_size, .usage = .{ .map_read = true, .copy_dst = true } });
    defer h.g.destroyBuffer(staging);

    const bind_layout = try h.g.createBindGroupLayout(.{ .entries = &.{
        .{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .read_only_storage, .min_binding_size = @sizeOf(@TypeOf(gpu_candidates)) } } },
        .{ .binding = 1, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .uniform, .min_binding_size = @sizeOf(gpu_culling.FrustumUniform) } } },
        .{ .binding = 2, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage, .min_binding_size = output_size } } },
    } });
    defer h.g.destroyBindGroupLayout(bind_layout);
    const compute_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{bind_layout} });
    defer h.g.destroyPipelineLayout(compute_layout);
    const shader = try h.g.createShaderModule(.{ .wgsl = plan12_cull_wgsl });
    defer h.g.destroyShaderModule(shader);
    const pipeline = try h.g.createComputePipeline(.{ .layout = compute_layout, .shader = shader });
    defer h.g.destroyComputePipeline(pipeline);
    const group = try h.g.createBindGroup(.{ .layout = bind_layout, .entries = &.{
        .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = input } } },
        .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = frustum_buffer } } },
        .{ .binding = 2, .resource = .{ .buffer = .{ .buffer = output } } },
    } });
    defer h.g.destroyBindGroup(group);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginComputePass(.{ .label = "plan 12 visible set" });
    try rec.setComputePipeline(pipeline);
    try rec.setBindGroup(0, group, &.{});
    try rec.dispatch(@intCast((specs.len + 63) / 64), 1, 1);
    try rec.endComputePass();
    try rec.copyBufferToBuffer(output, 0, staging, 0, output_size);
    try rec.finish();
    try h.g.submit(rec.slice());

    var words: [4 + specs.len]u32 = undefined;
    try h.g.readBufferBlocking(staging, 0, std.mem.sliceAsBytes(&words));
    const gpu_count = words[1];
    try std.testing.expectEqual(@as(u32, @intCast(cpu_visible.items.len)), gpu_count);
    var gpu_visible: [specs.len]u32 = undefined;
    @memcpy(gpu_visible[0..gpu_count], words[4 .. 4 + gpu_count]);
    std.mem.sort(u32, gpu_visible[0..gpu_count], {}, std.sort.asc(u32));
    try std.testing.expectEqualSlices(u32, cpu_visible.items, gpu_visible[0..gpu_count]);

    // The comparison does not adopt the GPU set. The recorder stays on the identifiable CPU fallback.
    try std.testing.expectEqual(culling.CullingExecutionMode.cpu_fallback, buf.effective_execution_mode);
    try std.testing.expectEqual(culling.FallbackReason.recorder_uses_cpu_draws, buf.effective_fallback_reason);
    // Production recording has no GPU culler hook, so it keeps the CPU set and names the fallback.
    try std.testing.expectEqual(culling.CullingExecutionMode.cpu_fallback, buf.recordProductionVisibleSet(null));
    try std.testing.expectEqual(culling.CullingExecutionMode.cpu_fallback, buf.effective_execution_mode);
    try std.testing.expectEqual(culling.FallbackReason.recorder_uses_cpu_draws, buf.effective_fallback_reason);
}
