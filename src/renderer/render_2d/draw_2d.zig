//! 2D draw-command renderer (`official.render.2d.draw`).
//!
//! Executes `graphics.DrawCommand` lists (UI, shapes, text, icons, gradients), clipping and queued sprite
//! quads on top of whatever graphics provider is active. It only needs the neutral `graphics.gpu` contract,
//! so swapping the provider never touches this package. Add `module()` after the graphics provider module.

const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");

pub const renderer = @import("renderer.zig");
pub const batcher = @import("batcher.zig");
pub const tessellate = @import("tessellate.zig");

pub const Renderer2D = renderer.Renderer2D;
pub const TextureId = renderer.TextureId;
pub const NdcVertex = renderer.NdcVertex;
pub const TexturedQuad = tessellate.TexturedQuad;
pub const ScissorRect = tessellate.ScissorRect;

pub const MODULE_OWNER_ID: u64 = 2029;
pub const PROVIDER_ID = "official.render.2d.draw";

fn graphicsService(app: *engine.App) !*graphics.GraphicsDeviceService {
    return graphics.getDeviceService(app) orelse error.MissingGraphicsDevice;
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const service = try graphicsService(app);
    try app.resources.insert(Renderer2D, try Renderer2D.init(app.allocator));
    errdefer _ = app.resources.remove(Renderer2D);
    const r2d = app.resources.get(Renderer2D).?;
    try service.registerRenderer(r2d.frameRenderer());
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (graphicsService(app)) |service| {
        _ = service.unregisterRenderer("official.render.2d.draw");
    } else |_| {}
    _ = app.resources.remove(Renderer2D);
}

pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = PROVIDER_ID,
            .version = "0.1.0",
            .required_capabilities = &.{"engine.graphics.device/1"},
        },
        .build = buildModule,
        .stop = stopModule,
    };
}

/// The live renderer, for callers that need direct access (text measurement context, diagnostics).
pub fn rendererOf(app: *engine.App) ?*Renderer2D {
    return app.resources.get(Renderer2D);
}

/// Queues a sprite quad given in physical pixels; it draws under the next frame's command list.
pub fn queueTexturedQuad(app: *engine.App, quad: TexturedQuad) !void {
    const r2d = rendererOf(app) orelse return error.Render2DNotRegistered;
    try r2d.queueTexturedQuad(quad);
}

/// Queues extracted sprites in order, with their textures and materials. `sprites` is the `items` slice of a
/// `render_2d.Render2DFrame`, in logical pixels; `dpi_scale` turns them into physical ones. The parameter is untyped
/// because this module does not depend on the sprite extraction module.
pub fn queueSprites(app: *engine.App, sprites: anytype, dpi_scale: f32) !void {
    const r2d = rendererOf(app) orelse return error.Render2DNotRegistered;
    const dpi = if (dpi_scale > 0) dpi_scale else 1.0;
    for (sprites) |sprite| try r2d.queueTexturedQuad(.{
        .x = sprite.screen_x * dpi,
        .y = sprite.screen_y * dpi,
        .width = sprite.screen_w * dpi,
        .height = sprite.screen_h * dpi,
        .rotation_rad = sprite.rotation_rad,
        .u0 = sprite.uv_min[0],
        .v0 = sprite.uv_min[1],
        .u1 = sprite.uv_max[0],
        .v1 = sprite.uv_max[1],
        .color = sprite.color,
        .texture = sprite.texture_id,
        .material_id = sprite.material_id,
        .material_params = sprite.material_params,
        .material_tint = sprite.material_tint,
    });
}

/// Queues a colored triangle in normalized device coordinates (y up); it draws under the next command list.
pub fn queueTriangleNdc(app: *engine.App, a: NdcVertex, b: NdcVertex, c: NdcVertex) !void {
    const r2d = rendererOf(app) orelse return error.Render2DNotRegistered;
    try r2d.queueTriangleNdc(a, b, c);
}

/// `UiTree.measure_text_fn` implementation. Pass `rendererOf(app)` as the context pointer.
pub fn measureTextWidth(raw_ctx: ?*anyopaque, content: []const u8, scale: f32) f32 {
    const ctx = raw_ctx orelse return @as(f32, @floatFromInt(content.len)) * 4.4 * (if (scale > 0.0) scale else 1.0);
    const r2d: *const Renderer2D = @ptrCast(@alignCast(ctx));
    return r2d.measureTextWidth(content, scale);
}

/// `UiTree.measure_text_with_font_fn` implementation. Pass `rendererOf(app)` as the context pointer.
pub fn measureTextWidthWithFont(raw_ctx: ?*anyopaque, font_id: u64, content: []const u8, scale: f32) f32 {
    const ctx = raw_ctx orelse return @as(f32, @floatFromInt(content.len)) * 4.4 * (if (scale > 0.0) scale else 1.0);
    const r2d: *const Renderer2D = @ptrCast(@alignCast(ctx));
    return r2d.measureTextWidthWithFont(font_id, content, scale);
}

test {
    _ = batcher;
    _ = tessellate;
}

test "a consumer selects the unicode fixture through registerFont and font_id" {
    const text_mod = @import("text");
    var r2d = try Renderer2D.init(std.testing.allocator);
    defer r2d.deinit();
    const arabic = "ب١";
    const fira_w = r2d.measureTextWidth(arabic, 2.0);
    try r2d.registerFont(1, text_mod.UNICODE_FIXTURE);
    const fixture_w = r2d.measureTextWidthWithFont(1, arabic, 2.0);
    try std.testing.expect(fixture_w != fira_w);
    try std.testing.expectEqual(fira_w, r2d.measureTextWidthWithFont(0, arabic, 2.0));
}

test "Renderer2D: two distinct TTF fonts (font_id = 0 and 1) produce distinct TextureSlot batches" {
    const text_mod = @import("text");
    var r2d = try Renderer2D.init(std.testing.allocator);
    defer r2d.deinit();

    try r2d.registerFont(1, text_mod.FIRA_SANS_REGULAR);
    try r2d.batcher.build(&.{
        .{ .text = .{ .x = 0, .y = 0, .content = "Default", .color = .{ .r = 1, .g = 1, .b = 1 }, .font_id = 0 } },
        .{ .text = .{ .x = 0, .y = 24, .content = "Custom", .color = .{ .r = 1, .g = 1, .b = 1 }, .font_id = 1 } },
    }, &.{}, &.{}, 1.0, r2d.atlases());

    try std.testing.expectEqual(@as(usize, 2), r2d.batcher.batches.items.len);
    try std.testing.expectEqual(batcher.TextureSlot.font, r2d.batcher.batches.items[0].texture);
    try std.testing.expectEqual(batcher.TextureSlot{ .font_id = 1 }, r2d.batcher.batches.items[1].texture);
}

test "Renderer2D: custom WGSL material_id != 0 produces distinct material Batch with params and tint" {
    var r2d = try Renderer2D.init(std.testing.allocator);
    defer r2d.deinit();

    const custom_wgsl =
        \\@fragment fn fs_main() -> @location(0) vec4<f32> {
        \\    return vec4<f32>(1.0, 0.0, 1.0, 1.0);
        \\}
    ;
    try r2d.registerMaterial(5, custom_wgsl, .alpha);
    try std.testing.expect(r2d.materials.contains(5));

    const custom_tint = graphics.Color{ .r = 0.25, .g = 0.5, .b = 0.75, .a = 0.9 };
    try r2d.batcher.build(&.{
        .{ .rect = .{ .x = 0, .y = 0, .width = 10, .height = 10, .color = .{ .r = 1, .g = 1, .b = 1 } } },
        .{ .rect = .{
            .x = 12,
            .y = 0,
            .width = 10,
            .height = 10,
            .color = .{ .r = 1, .g = 1, .b = 1 },
            .material_id = 5,
            .material_params = .{ 0.1, 0.2, 0.3, 0.4 },
            .material_tint = custom_tint,
        } },
    }, &.{}, &.{}, 1.0, r2d.atlases());

    try std.testing.expectEqual(@as(usize, 2), r2d.batcher.batches.items.len);
    try std.testing.expectEqual(@as(u64, 0), r2d.batcher.batches.items[0].material_id);
    const mat_batch = r2d.batcher.batches.items[1];
    try std.testing.expectEqual(@as(u64, 5), mat_batch.material_id);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), mat_batch.material_params[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), mat_batch.material_params[3], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), mat_batch.material_tint.r, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), mat_batch.material_tint.a, 1e-6);
}

test {
    _ = renderer;
}
