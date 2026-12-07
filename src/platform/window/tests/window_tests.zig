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
