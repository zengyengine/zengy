//! CPU-only acceptance tests for independent GPU hooks and rollback guarantees.
const std = @import("std");
const graphics = @import("graphics");
const prism = @import("prism");

const gpu = graphics.gpu;
const testing = std.testing;

const Probe = struct {
    events: [8]u8 = @splat(0),
    count: usize = 0,

    fn add(self: *Probe, event: u8) void {
        self.events[self.count] = event;
        self.count += 1;
    }
};

fn compute(raw: ?*anyopaque, hook: *prism.RenderExtensionContext) anyerror!void {
    const probe: *Probe = @ptrCast(@alignCast(raw.?));
    probe.add('c');
    try hook.frame.recorder.beginComputePass(.{ .label = "compute extension" });
    try hook.frame.recorder.dispatch(1, 1, 1);
    try hook.frame.recorder.endComputePass();
}

fn render(raw: ?*anyopaque, hook: *prism.RenderExtensionContext) anyerror!void {
    const probe: *Probe = @ptrCast(@alignCast(raw.?));
    probe.add('r');
    const rec = hook.frame.recorder;
    const colors = [_]gpu.ColorAttachment{try hook.hdrColorAttachment()};
    try rec.beginRenderPass(.{ .label = "transparent extension", .color_attachments = &colors });
    try rec.draw(6, 12, 0, 0);
    try rec.endRenderPass();
}

fn broken(_: ?*anyopaque, hook: *prism.RenderExtensionContext) anyerror!void {
    // A failed extension must not leave an unfinished pass in the shared recorder.
    try hook.frame.recorder.beginComputePass(.{ .label = "partial extension" });
    try hook.frame.recorder.dispatch(1, 1, 1);
    return error.IntentionalFailure;
}

fn headlessInput(recorder: *gpu.CommandRecorder) graphics.frame.FrameInput {
    return .{
        .device = undefined,
        .recorder = recorder,
        .textures = undefined,
        .target = .{ .width = 64, .height = 64, .dpi_scale = 1, .color_format = .rgba8_unorm },
        .clear = .{},
        .draw_commands = &.{},
    };
}

test "0.5: independent compute/render hooks obey dependencies and preserve HDR" {
    var registry = prism.extensions.ExtensionRegistry.init(testing.allocator);
    defer registry.deinit();
    var probe = Probe{};
    try registry.registerHook(.{
        .id = "particle.compute",
        .owner_id = 1,
        .point = .after_opaque,
        .priority = 200,
        .ctx = &probe,
        .execute = compute,
    });
    try registry.registerHook(.{
        .id = "particle.render",
        .owner_id = 1,
        .point = .after_opaque,
        .priority = -100,
        .after = &.{"particle.compute"},
        .accesses = &.{.{ .resource = .scene_color, .mode = .write }},
        .ctx = &probe,
        .execute = render,
    });

    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    var input = headlessInput(&recorder);
    var hook = prism.RenderExtensionContext{
        .point = .after_opaque,
        .view_id = prism.RenderViewId.invalid,
        .frame_epoch = 1,
        .frame = &input,
        .scene_color = .{ .index = 1, .generation = 1 },
    };
    try testing.expectEqual(@as(usize, 2), try registry.executePoint(&hook));
    try testing.expectEqualStrings("cr", probe.events[0..probe.count]);
    try recorder.finish();
    try testing.expectEqual(@as(usize, 6), recorder.slice().len);

    try testing.expectError(error.UnknownRenderHookDependency, registry.registerHook(.{
        .id = "invalid.after",
        .owner_id = 2,
        .point = .after_opaque,
        .after = &.{"nonexistent"},
        .execute = broken,
    }));
    try testing.expectEqual(@as(usize, 2), registry.count());
    try testing.expectEqual(@as(usize, 2), registry.unregisterByOwner(1));
    try testing.expectEqual(@as(usize, 0), registry.count());
}

test "0.5: optional failed hook rolls back command recording and frame bookkeeping" {
    var registry = prism.extensions.ExtensionRegistry.init(testing.allocator);
    defer registry.deinit();
    var probe = Probe{};
    try registry.registerHook(.{
        .id = "bad.optional",
        .owner_id = 1,
        .point = .after_opaque,
        .failure = .skip_pass,
        .execute = broken,
    });
    try registry.registerHook(.{
        .id = "good.compute",
        .owner_id = 2,
        .point = .after_opaque,
        .ctx = &probe,
        .execute = compute,
    });
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    var input = headlessInput(&recorder);
    var hook = prism.RenderExtensionContext{
        .point = .after_opaque,
        .view_id = prism.RenderViewId.invalid,
        .frame_epoch = 1,
        .frame = &input,
    };
    try testing.expectEqual(@as(usize, 1), try registry.executePoint(&hook));
    try recorder.finish();
    try testing.expectEqualStrings("c", probe.events[0..probe.count]);
    try testing.expectEqual(@as(usize, 3), recorder.slice().len);
    try testing.expect(!input.color_target_used);
}

test "0.5: resource access and hook ordering are validated before insertion" {
    var registry = prism.extensions.ExtensionRegistry.init(testing.allocator);
    defer registry.deinit();
    try registry.registerHook(.{
        .id = "later",
        .owner_id = 1,
        .point = .before_tonemap,
        .execute = broken,
    });
    try testing.expectError(error.InvalidRenderHookDependencyOrder, registry.registerHook(.{
        .id = "earlier",
        .owner_id = 1,
        .point = .before_opaque,
        .after = &.{"later"},
        .execute = broken,
    }));
    try testing.expectError(error.InvalidExtensionResourceAccess, registry.registerHook(.{
        .id = "cannot-write-depth",
        .owner_id = 1,
        .point = .after_opaque,
        .accesses = &.{.{ .resource = .depth, .mode = .write }},
        .execute = broken,
    }));
    try testing.expectEqual(@as(usize, 1), registry.count());
}

test "0.5: a failed prerequisite prevents a dependent draw in the same frame" {
    var registry = prism.extensions.ExtensionRegistry.init(testing.allocator);
    defer registry.deinit();
    var probe = Probe{};
    try registry.registerHook(.{
        .id = "simulation",
        .owner_id = 1,
        .point = .before_bloom,
        .failure = .skip_pass,
        .execute = broken,
    });
    try registry.registerHook(.{
        .id = "dependent.render",
        .owner_id = 1,
        .point = .before_bloom,
        .after = &.{"simulation"},
        .ctx = &probe,
        .accesses = &.{.{ .resource = .scene_color, .mode = .write }},
        .execute = render,
    });
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    var input = headlessInput(&recorder);
    var context = prism.RenderExtensionContext{
        .point = .before_bloom,
        .view_id = prism.RenderViewId.invalid,
        .frame_epoch = 3,
        .frame = &input,
        .scene_color = .{ .index = 1, .generation = 1 },
    };
    try testing.expectEqual(@as(usize, 0), try registry.executePoint(&context));
    try testing.expectEqual(@as(usize, 0), probe.count);
    try testing.expectEqual(@as(usize, 0), recorder.slice().len);
    try recorder.finish();
}


test "0.5: unregisterHook removes only the rejected composite hook" {
    var registry = prism.extensions.ExtensionRegistry.init(testing.allocator);
    defer registry.deinit();
    try registry.registerHook(.{
        .id = "existing",
        .owner_id = 7,
        .point = .before_bloom,
        .execute = broken,
    });
    try registry.registerHook(.{
        .id = "rejected.composite",
        .owner_id = 7,
        .point = .before_bloom,
        .execute = broken,
    });
    try testing.expect(registry.unregisterHook("rejected.composite"));
    try testing.expectEqual(@as(usize, 1), registry.count());
    try testing.expect(!registry.unregisterHook("rejected.composite"));
    try testing.expectEqual(@as(usize, 1), registry.unregisterByOwner(7));
}
