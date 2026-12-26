//! Checks the full-resolution screen-transport composite shader on synthetic inputs: it must reconstruct noisy diffuse
//! light on rough surfaces without spreading single outliers, and leave smooth surfaces unfiltered.
const std = @import("std");
const graphics = @import("graphics");
const gpu = graphics.gpu;
const Harness = @import("gpu_device_tests.zig").Harness;

const size = 16;
const Texel = [4]f32;
const Image = [size * size]Texel;
const outlier_x = 8;
const outlier_y = 8;

const fullscreen_vs =
    \\struct Out { @builtin(position) position: vec4<f32>, @location(0) ndc: vec2<f32> };
    \\@vertex fn main(@builtin(vertex_index) index: u32) -> Out {
    \\    let ndc = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u)) * 2.0 - 1.0;
    \\    return Out(vec4<f32>(ndc, 0.0, 1.0), ndc);
    \\}
;

const Input = struct {
    /// Lighting delta per pixel.
    delta: Image,
    /// Octahedral normal (0, 0), depth and roughness per pixel.
    guide: Image = @splat(.{ 0, 0, surface_depth, 1 }),
    roughness: f32 = 1,

    const surface_depth = 0.5;
};

fn at(x: usize, y: usize) usize {
    return y * size + x;
}

/// Runs the composite over a black HDR image and returns its output, which is then the filtered delta.
fn composite(h: *Harness, input: *const Input) !Image {
    const black: Image = @splat(.{ 0, 0, 0, 1 });
    // The surface stores the normal and the roughness as the low byte of a packed colour.
    const surface: Image = @splat(.{ 0, 0, @round(input.roughness * 255.0), 0 });
    var textures: [4]gpu.TextureHandle = undefined;
    var views: [4]gpu.TextureViewHandle = undefined;
    for ([_]*const Image{ &black, &input.delta, &input.guide, &surface }, &textures, &views) |image, *texture, *view| {
        texture.* = try h.g.createTexture(.{ .width = size, .height = size, .format = .rgba32_float, .usage = .{ .texture_binding = true, .copy_dst = true } });
        try h.g.writeTexture(.{ .texture = texture.* }, std.mem.sliceAsBytes(image), .{ .bytes_per_row = size * @sizeOf(Texel), .rows_per_image = size }, .{ .width = size, .height = size });
        view.* = try h.g.createTextureView(.{ .texture = texture.* });
    }
    defer for (textures, views) |texture, view| {
        h.g.destroyTextureView(view);
        h.g.destroyTexture(texture);
    };
    const depth = try h.g.createTexture(.{ .width = size, .height = size, .format = .depth32_float, .usage = .{ .texture_binding = true, .render_attachment = true } });
    defer h.g.destroyTexture(depth);
    const depth_view = try h.g.createTextureView(.{ .texture = depth });
    defer h.g.destroyTextureView(depth_view);
    const target = try h.g.createTexture(.{ .width = size, .height = size, .format = .rgba32_float, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer h.g.destroyTexture(target);
    const target_view = try h.g.createTextureView(.{ .texture = target });
    defer h.g.destroyTextureView(target_view);
    const params = [4]u32{ size, size, size, size };
    const uniform = try h.g.createBuffer(.{ .size = @sizeOf(@TypeOf(params)), .usage = .{ .uniform = true, .copy_dst = true } });
    defer h.g.destroyBuffer(uniform);
    try h.g.writeBuffer(uniform, 0, std.mem.asBytes(&params));

    const fragment: gpu.ShaderStages = .{ .fragment = true };
    const color: @FieldType(gpu.BindGroupLayoutEntry, "kind") = .{ .texture = .{ .sample_type = .unfilterable_float } };
    const images_layout = try h.g.createBindGroupLayout(.{ .entries = &.{
        .{ .binding = 0, .visibility = fragment, .kind = color },
        .{ .binding = 1, .visibility = fragment, .kind = color },
        .{ .binding = 2, .visibility = fragment, .kind = color },
        .{ .binding = 3, .visibility = fragment, .kind = .{ .texture = .{ .sample_type = .depth } } },
        .{ .binding = 4, .visibility = fragment, .kind = color },
    } });
    defer h.g.destroyBindGroupLayout(images_layout);
    const params_layout = try h.g.createBindGroupLayout(.{ .entries = &.{.{ .binding = 0, .visibility = fragment, .kind = .{ .buffer = .{ .type = .uniform } } }} });
    defer h.g.destroyBindGroupLayout(params_layout);
    const images_group = try h.g.createBindGroup(.{ .layout = images_layout, .entries = &.{
        .{ .binding = 0, .resource = .{ .texture_view = views[0] } },
        .{ .binding = 1, .resource = .{ .texture_view = views[1] } },
        .{ .binding = 2, .resource = .{ .texture_view = views[2] } },
        .{ .binding = 3, .resource = .{ .texture_view = depth_view } },
        .{ .binding = 4, .resource = .{ .texture_view = views[3] } },
    } });
    defer h.g.destroyBindGroup(images_group);
    const params_group = try h.g.createBindGroup(.{ .layout = params_layout, .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = uniform } } }} });
    defer h.g.destroyBindGroup(params_group);
    const pipeline_layout = try h.g.createPipelineLayout(.{ .bind_group_layouts = &.{ images_layout, params_layout } });
    defer h.g.destroyPipelineLayout(pipeline_layout);
    const vs = try h.g.createShaderModule(.{ .wgsl = fullscreen_vs });
    defer h.g.destroyShaderModule(vs);
    const fs = try h.g.createShaderModule(.{ .wgsl = @embedFile("screen_transport_composite_fs.wgsl") });
    defer h.g.destroyShaderModule(fs);
    const pipeline = try h.g.createRenderPipeline(.{
        .layout = pipeline_layout,
        .shader = vs,
        .fragment_shader = fs,
        .vertex_entry = "main",
        .fragment_entry = "main",
        .color_targets = &.{.{ .format = .rgba32_float }},
    });
    defer h.g.destroyRenderPipeline(pipeline);

    var rec = gpu.CommandRecorder.init(std.testing.allocator);
    defer rec.deinit();
    try rec.beginRenderPass(.{ .color_attachments = &.{}, .depth = .{ .view = depth_view, .depth_clear = Input.surface_depth } });
    try rec.endRenderPass();
    try rec.beginRenderPass(.{ .color_attachments = &.{.{ .target = .{ .view = target_view } }} });
    try rec.setRenderPipeline(pipeline);
    try rec.setBindGroup(0, images_group, &.{});
    try rec.setBindGroup(1, params_group, &.{});
    try rec.draw(3, 1, 0, 0);
    try rec.endRenderPass();
    try rec.finish();
    try h.g.submit(rec.slice());

    const bytes = try h.readTexture(target, size, size, @sizeOf(Texel));
    defer std.testing.allocator.free(bytes);
    var result: Image = undefined;
    @memcpy(std.mem.sliceAsBytes(&result), bytes);
    return result;
}

test "rough surfaces do not spread a single bright ray over the filter footprint" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();
    var input = Input{ .delta = @splat(.{ 0.01, 0.01, 0.01, 0 }) };
    input.delta[at(outlier_x, outlier_y)] = .{ 50, 40, 30, 0 };
    const image = try composite(&h, &input);
    for (image) |texel| {
        try std.testing.expect(texel[0] > 0.005 and texel[0] < 0.03);
    }

    // The same outlier next to a much brighter surface at another depth, whose taps have no weight here.
    for (0..size) |y| {
        for (0..outlier_x) |x| {
            input.delta[at(x, y)] = .{ 500, 500, 500, 0 };
            input.guide[at(x, y)][2] = 0.1;
        }
    }
    const beside_edge = try composite(&h, &input);
    for (0..size) |y| {
        for (outlier_x..size) |x| try std.testing.expect(beside_edge[at(x, y)][0] < 0.03);
    }
}

test "rough surfaces keep the energy of constant and sparse diffuse light" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();
    const constant = try composite(&h, &.{ .delta = @splat(.{ 0.2, -0.1, 0.4, 0 }) });
    // A negative sum is clamped because the HDR input is black.
    for (constant) |texel| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.2), texel[0], 1e-4);
        try std.testing.expectEqual(@as(f32, 0), texel[1]);
        try std.testing.expectApproxEqAbs(@as(f32, 0.4), texel[2], 1e-4);
    }

    // One pixel in four has light, as with one ray per pixel after a camera cut.
    var sparse = Input{ .delta = @splat(.{ 0, 0, 0, 0 }) };
    for (0..size / 2) |y| {
        for (0..size / 2) |x| sparse.delta[at(2 * x, 2 * y)] = .{ 1, 1, 1, 0 };
    }
    const image = try composite(&h, &sparse);
    var sum: f32 = 0;
    for (2..size - 2) |y| {
        for (2..size - 2) |x| sum += image[at(x, y)][0];
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), sum / ((size - 4) * (size - 4)), 0.04);
}

test "smooth surfaces keep the unfiltered delta" {
    var h = try Harness.init(std.testing.allocator);
    defer h.deinit();
    var input = Input{ .delta = @splat(.{ 0.01, 0.01, 0.01, 0 }), .guide = @splat(.{ 0, 0, Input.surface_depth, 0 }), .roughness = 0 };
    input.delta[at(outlier_x, outlier_y)] = .{ 50, 40, 30, 0 };
    const image = try composite(&h, &input);
    for (image, input.delta) |texel, delta| try std.testing.expectEqual(delta[0..3].*, texel[0..3].*);
}
