//! Window & Input Package Tests (`src/platform/window/tests/window_tests.zig`).
//!
//! Validates Phase 5 `WindowService` and `InputService` lifecycle, resize,
//! close requests, event emission, and clean service unregistration on shutdown.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const window = @import("window");

test "WindowService lifecycle, resize, close, and InputService state" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.initialize();

    const w_entry = try app.services.getService("engine.window", 1);
    const win: *window.WindowService = @ptrCast(@alignCast(@constCast(w_entry.api_ptr)));

    const i_entry = try app.services.getService("engine.input", 1);
    const input: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));

    const wh = try win.createWindow(.{ .title = "Window Test", .width = 800, .height = 600 });
    try testing.expectEqual(@as(u32, 800), win.getSize(wh).?.width);

    try testing.expect(win.resize(wh, 1280, 720));
    try testing.expectEqual(@as(u32, 1280), win.getSize(wh).?.width);

    try testing.expect(win.requestClose(wh));
    try testing.expect(win.shouldClose(wh));

    input.beginFrame();
    input.injectKey('A', true);
    try testing.expect(input.isKeyDown('A'));
    try testing.expect(input.wasKeyPressed('A'));

    app.shutdown();
    try testing.expectError(error.ProviderNotFound, app.services.getService("engine.window", 1));
}

test "InputService preserves rapid digital transitions and releases held input on focus loss" {
    var input: window.InputService = .{};
    input.beginFrame();

    input.injectKey(4, true);
    input.injectMouseButton(.left, true);
    input.injectKey(4, false);
    input.injectMouseButton(.left, false);

    try testing.expect(input.wasKeyPressed(4));
    try testing.expect(input.wasKeyReleased(4));
    try testing.expect(!input.isKeyDown(4));
    try testing.expect(input.wasMouseClicked(.left));
    try testing.expect(input.wasMouseReleased(.left));
    try testing.expect(!input.isMouseDown(.left));
    const rapid_events = input.inputTransitions();
    try testing.expectEqual(@as(usize, 4), rapid_events.len);
    try testing.expectEqual(@as(u8, 4), rapid_events[0].control.key);
    try testing.expect(rapid_events[1].control.mouse == .left);
    try testing.expect(!rapid_events[2].down);
    try testing.expect(!rapid_events[3].down);

    input.beginFrame();
    try testing.expectEqual(@as(usize, 0), input.inputTransitions().len);
    try testing.expect(!input.wasKeyPressed(4));
    try testing.expect(!input.wasKeyReleased(4));
    try testing.expect(!input.wasMouseClicked(.left));
    try testing.expect(!input.wasMouseReleased(.left));

    input.injectKey(5, true);
    input.injectMouseButton(.right, true);
    input.injectModifiers(.{ .shift = true, .ctrl = true });
    input.releaseAll();
    try testing.expect(!input.isKeyDown(5));
    try testing.expect(input.wasKeyReleased(5));
    try testing.expect(!input.isMouseDown(.right));
    try testing.expect(input.wasMouseReleased(.right));
    try testing.expect(!input.modifiers.shift);
    try testing.expect(!input.modifiers.ctrl);
}

const pacing = window.frame_pacing;

/// Runs `frames` frames whose work and presentation take `frame_ns`, and returns the average frame time.
fn averageFrameNs(frame_ns: u64, frames: u64, limits: pacing.Limits) u64 {
    var now: u64 = 1000;
    var pacer: pacing.FramePacer = .init(now);
    for (0..frames) |_| {
        now += frame_ns;
        now += pacer.endFrame(now, limits);
    }
    return (now - 1000) / frames;
}

fn hzToNs(hz: f64) u64 {
    return @intFromFloat(std.time.ns_per_s / hz);
}

test "FramePacer adds no wait to a loop that the display paces" {
    for ([_]f32{ 59.94, 60, 120, 144, 240 }) |hz| {
        const refresh = hzToNs(hz);
        try testing.expectEqual(refresh, averageFrameNs(refresh, 1000, .{ .refresh_hz = hz }));
    }
    // A display that does not report its rate, and a loop slower than the display.
    try testing.expectEqual(hzToNs(60), averageFrameNs(hzToNs(60), 1000, .{}));
    try testing.expectEqual(hzToNs(20), averageFrameNs(hzToNs(20), 1000, .{ .refresh_hz = 60 }));
}

test "FramePacer lets a swapchain refill after a hitch without waiting" {
    const refresh = hzToNs(60);
    var now: u64 = 0;
    var pacer: pacing.FramePacer = .init(now);
    for ([_]u64{ refresh, 5 * refresh, 1000, 1000, 1000, refresh, refresh }) |frame_ns| {
        now += frame_ns;
        try testing.expectEqual(@as(u64, 0), pacer.endFrame(now, .{ .refresh_hz = 60 }));
    }
}

test "FramePacer waits when nothing blocks the loop" {
    // Close to the refresh rate, not a busy loop.
    const average = averageFrameNs(10_000, 1000, .{ .refresh_hz = 60 });
    try testing.expect(average > hzToNs(70) and average < hzToNs(60));
    try testing.expect(averageFrameNs(0, 1000, .{}) > hzToNs(70));
}

test "FramePacer holds the average rate of a cap and does not catch up a hitch" {
    try testing.expectApproxEqAbs(@as(f64, @floatFromInt(hzToNs(100))), @as(f64, @floatFromInt(averageFrameNs(2_000_000, 1000, .{ .max_fps = 100, .refresh_hz = 60 }))), 10);
    // A cap above the pace of the display does nothing.
    try testing.expectEqual(hzToNs(60), averageFrameNs(hzToNs(60), 1000, .{ .max_fps = 100, .refresh_hz = 60 }));
    // Values that are not rates follow the display.
    for ([_]f32{ 0, -5, std.math.nan(f32), std.math.inf(f32) }) |fps| {
        try testing.expectEqual(hzToNs(144), averageFrameNs(hzToNs(144), 100, .{ .max_fps = fps, .refresh_hz = 144 }));
    }

    var pacer: pacing.FramePacer = .init(0);
    const limits: pacing.Limits = .{ .max_fps = 100 };
    // An oversleep of 1 ms shortens the next wait.
    try testing.expectEqual(@as(u64, 8_000_000), pacer.endFrame(2_000_000, limits));
    try testing.expectEqual(@as(u64, 7_000_000), pacer.endFrame(13_000_000, limits));
    try testing.expectEqual(@as(u64, 0), pacer.endFrame(500_000_000, limits));
    try testing.expectEqual(@as(u64, 9_000_000), pacer.endFrame(501_000_000, limits));
}

test "InputService reports key auto-repeat apart from the press edge" {
    var input: window.InputService = .{};
    const key = window.KeyCode.backspace;
    input.beginFrame();
    input.injectKeyRepeat(key);
    try testing.expect(!input.wasKeyPressedOrRepeated(key));
    input.injectKey(key, true);
    try testing.expect(input.wasKeyPressed(key) and input.wasKeyPressedOrRepeated(key));

    input.beginFrame();
    try testing.expect(!input.wasKeyPressedOrRepeated(key));
    input.injectKeyRepeat(key);
    try testing.expect(!input.wasKeyPressed(key));
    try testing.expect(input.wasKeyPressedOrRepeated(key));
    try testing.expectEqual(@as(usize, 0), input.inputTransitions().len);

    input.beginFrame();
    input.releaseAll();
    input.injectKeyRepeat(key);
    try testing.expect(!input.wasKeyPressedOrRepeated(key));
}
