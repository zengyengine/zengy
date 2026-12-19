//! Graphics Device Package Tests (`src/renderer/gpu/tests/graphics_tests.zig`).
//!
//! Validates Phase 5 `GraphicsDeviceService`: topological dependency on `official.window`,
//! `render_extract_enabled` toggle, draw command submission, `present()`, and
//! explicit `error.DeviceUnavailable` reporting when device is lost.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");

test "GraphicsDeviceService surface lifecycle, present, and device-lost error" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    // Register in reverse dependency order to verify topological resolution.
    try app.registerModule(graphics.module());
    try app.registerModule(window.module());
    try app.initialize();

    try testing.expect(app.scheduler.render_extract_enabled);

    const w_entry = try app.services.getService("engine.window", 1);
    const win: *window.WindowService = @ptrCast(@alignCast(@constCast(w_entry.api_ptr)));

    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));

    const wh = try win.createWindow(.{ .title = "Gfx Test", .width = 800, .height = 600 });
    const rt = try gfx.createSurface(@bitCast(wh), 800, 600);

    try gfx.beginFrame(rt);
    try gfx.submitDrawCommands(rt, &.{
        .{ .clear = .{ .r = 0.1, .g = 0.1, .b = 0.12 } },
        .{ .rect = .{ .x = 10, .y = 10, .width = 100, .height = 40, .color = .{ .r = 0.2, .g = 0.6, .b = 0.9 } } },
    });
    _ = try gfx.present(rt);
    try testing.expectEqual(@as(?u64, 1), gfx.presentedFrames(rt));

    try testing.expect(gfx.resizeSurface(rt, 1280, 720));

    // Simulate GPU device loss.
    gfx.setDeviceAvailable(false);
    try testing.expectError(error.DeviceUnavailable, gfx.beginFrame(rt));

    app.shutdown();
    try testing.expect(!app.scheduler.render_extract_enabled);
}

test "GraphicsDeviceService delegates lifecycle and DrawCommands to BackendVTable" {
    const MockBackend = struct {
        created: usize = 0,
        resized_w: u32 = 0,
        resized_h: u32 = 0,
        presented: usize = 0,
        last_cmd_count: usize = 0,
        destroyed: usize = 0,

        fn onCreate(ctx: *anyopaque, _: graphics.RenderTargetHandle, _: u64, _: u32, _: u32) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.created += 1;
        }
        fn onResize(ctx: *anyopaque, _: graphics.RenderTargetHandle, w: u32, h: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.resized_w = w;
            self.resized_h = h;
        }
        fn onDestroy(ctx: *anyopaque, _: graphics.RenderTargetHandle) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.destroyed += 1;
        }
        fn onPresent(ctx: *anyopaque, _: graphics.RenderTargetHandle, cmds: []const graphics.DrawCommand) !graphics.PresentResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.presented += 1;
            self.last_cmd_count = cmds.len;
            return .presented;
        }
    };

    var mock = MockBackend{};
    const vtable = graphics.BackendVTable{
        .on_create_surface = MockBackend.onCreate,
        .on_resize_surface = MockBackend.onResize,
        .on_destroy_surface = MockBackend.onDestroy,
        .on_present = MockBackend.onPresent,
    };

    var svc = graphics.GraphicsDeviceService.initWithBackend(testing.allocator, &vtable, &mock, .{});
    defer svc.deinit();

    const rt = try svc.createSurface(1, 800, 600);
    try testing.expectEqual(@as(usize, 1), mock.created);

    try testing.expect(svc.resizeSurface(rt, 1920, 1080));
    try testing.expectEqual(@as(u32, 1920), mock.resized_w);
    try testing.expectEqual(@as(u32, 1080), mock.resized_h);

    try svc.beginFrame(rt);
    try svc.submitDrawCommands(rt, &.{
        .{ .clear = .{ .r = 0.1, .g = 0.1, .b = 0.1 } },
        .{ .rect = .{ .x = 0, .y = 0, .width = 50, .height = 50, .color = .{ .r = 1, .g = 0, .b = 0 } } },
    });
    _ = try svc.present(rt);

    try testing.expectEqual(@as(usize, 1), mock.presented);
    try testing.expectEqual(@as(usize, 2), mock.last_cmd_count);
    try testing.expectEqual(@as(?u64, 1), svc.presentedFrames(rt));

    try testing.expect(svc.destroySurface(rt));
    try testing.expectEqual(@as(usize, 1), mock.destroyed);
}

test "skipped presents are reported and not counted as presented frames" {
    const SkipBackend = struct {
        skip: bool = false,
        fn onPresent(ctx: *anyopaque, _: graphics.RenderTargetHandle, _: []const graphics.DrawCommand) !graphics.PresentResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return if (self.skip) .skipped else .presented;
        }
    };
    var backend_state = SkipBackend{};
    const vtable = graphics.BackendVTable{ .on_present = SkipBackend.onPresent };
    var svc = graphics.GraphicsDeviceService.initWithBackend(testing.allocator, &vtable, &backend_state, .{});
    defer svc.deinit();
    const rt = try svc.createSurface(1, 64, 64);

    try svc.beginFrame(rt);
    try testing.expectEqual(graphics.PresentResult.presented, try svc.present(rt));
    backend_state.skip = true; // e.g. the window was minimized
    try svc.beginFrame(rt);
    try testing.expectEqual(graphics.PresentResult.skipped, try svc.present(rt));
    try svc.beginFrame(rt);
    try testing.expectEqual(graphics.PresentResult.skipped, try svc.present(rt));

    try testing.expectEqual(@as(?u64, 1), svc.presentedFrames(rt));
    try testing.expectEqual(@as(?u64, 2), svc.skippedFrames(rt));
}

test "TextureStore churn keeps free slots in its entry map" {
    const gpu = graphics.gpu;
    // Hands out generational texture handles like a real provider: a freed slot comes back with a new generation.
    const FakeDevice = struct {
        next: u32 = 0,
        live: usize = 0,

        fn self_(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn createTexture(ctx: *anyopaque, _: gpu.TextureDesc) anyerror!gpu.TextureHandle {
            const s = self_(ctx);
            s.next += 1;
            s.live += 1;
            return .{ .index = s.next % 64, .generation = s.next };
        }
        fn destroyTexture(ctx: *anyopaque, _: gpu.TextureHandle) void {
            self_(ctx).live -= 1;
        }
        fn writeTexture(_: *anyopaque, _: gpu.TextureCopyLocation, _: []const u8, _: gpu.BufferLayout, _: gpu.Extent3D) anyerror!void {}
        fn createView(ctx: *anyopaque, _: gpu.TextureViewDesc) anyerror!gpu.TextureViewHandle {
            return .{ .index = 0, .generation = self_(ctx).next };
        }
        fn destroyView(_: *anyopaque, _: gpu.TextureViewHandle) void {}
    };
    var fake: FakeDevice = .{};
    var vtable: gpu.GpuDevice.VTable = undefined;
    vtable.create_texture = FakeDevice.createTexture;
    vtable.destroy_texture = FakeDevice.destroyTexture;
    vtable.write_texture = FakeDevice.writeTexture;
    vtable.create_texture_view = FakeDevice.createView;
    vtable.destroy_texture_view = FakeDevice.destroyView;
    const device: gpu.GpuDevice = .{ .ctx = &fake, .vtable = &vtable };

    var store = graphics.textures.TextureStore.init(testing.allocator);
    defer store.deinit(device);
    const pixel = [_]u8{ 255, 255, 255, 255 };
    // A steady set of textures plus streamed ones that are loaded and unloaded; ids are never reused.
    var steady: [40]graphics.TextureId = undefined;
    for (&steady) |*id| id.* = try store.createRgba8(device, 1, 1, &pixel, true);
    var streamed: [8]graphics.TextureId = undefined;
    for (&streamed) |*id| id.* = try store.createRgba8(device, 1, 1, &pixel, true);
    for (0..5_000) |i| {
        const slot = i % streamed.len;
        store.destroy(device, streamed[slot]);
        streamed[slot] = try store.createRgba8(device, 1, 1, &pixel, true);
    }
    try testing.expectEqual(@as(usize, 48), store.entries.count());
    try testing.expectEqual(@as(usize, 48), fake.live);
    for (steady) |id| try testing.expect(store.get(id) != null);
    // Tombstones must not take over the free slots, or every lookup of a missing id probes the whole table.
    const map = &store.entries;
    var free: usize = 0;
    for (map.metadata.?[0..map.capacity()]) |slot| {
        if (slot.isFree()) free += 1;
    }
    try testing.expect(free * 4 >= map.capacity() - map.count());
}
