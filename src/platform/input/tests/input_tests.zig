const std = @import("std");
const engine = @import("engine");
const window = @import("window");
const input = @import("input");

test {
    _ = @import("advanced_tests.zig");
}

test "ButtonInput tracks pressed, justPressed, and justReleased transitions" {
    var keys: input.ButtonInput(input.KeyCode) = .{};
    try std.testing.expect(!keys.pressed(.key_w));

    keys.press(.key_w);
    try std.testing.expect(keys.pressed(.key_w));
    try std.testing.expect(keys.justPressed(.key_w));
    try std.testing.expect(!keys.justReleased(.key_w));

    keys.beginFrame();
    try std.testing.expect(keys.pressed(.key_w));
    try std.testing.expect(!keys.justPressed(.key_w));

    keys.release(.key_w);
    try std.testing.expect(!keys.pressed(.key_w));
    try std.testing.expect(keys.justReleased(.key_w));
}

test "GamepadState D-Pad and deadzone axis filtering" {
    var gp: input.GamepadState = .{ .connected = true, .deadzone = 0.15 };
    gp.setName("DualSense Wireless Controller");
    try std.testing.expectEqualStrings("DualSense Wireless Controller", gp.name());

    gp.buttons.press(.dpad_right);
    gp.buttons.press(.dpad_up);
    const dp = gp.dpad();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), dp[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), dp[1], 1e-4);

    gp.axes[@backingInt(input.GamepadAxis.left_stick_x)] = 0.10; // below deadzone
    gp.axes[@backingInt(input.GamepadAxis.left_stick_y)] = -0.80;
    const ls = gp.leftStick();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), ls[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -0.80), ls[1], 1e-4);

    gp.touchpad_fingers[0] = .{ .down = true, .x = 0.42, .y = 0.75, .pressure = 1.0 };
    gp.touchpad_finger_count = 1;
    const f0 = gp.touchpadFinger(0).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.42), f0.x, 1e-4);
    try std.testing.expect(gp.touchpadFinger(1) == null);
}

test "GamepadState disconnect clears held controls and reports release edges" {
    var gp: input.GamepadState = .{ .connected = true, .instance_id = 42 };
    gp.buttons.press(.south);
    gp.axes[@backingInt(input.GamepadAxis.left_stick_x)] = 0.75;
    gp.touchpad_fingers[0] = .{ .down = true, .x = 0.5, .y = 0.25, .pressure = 0.8 };
    gp.touchpad_finger_count = 1;

    gp.buttons.beginFrame();
    gp.disconnect();

    try std.testing.expect(!gp.connected);
    try std.testing.expectEqual(@as(u32, 0), gp.instance_id);
    try std.testing.expect(!gp.buttons.pressed(.south));
    try std.testing.expect(gp.buttons.justReleased(.south));
    try std.testing.expectEqual(@as(f32, 0.0), gp.axes[@backingInt(input.GamepadAxis.left_stick_x)]);
    try std.testing.expectEqual(@as(u8, 0), gp.touchpad_finger_count);
    try std.testing.expect(gp.name().len == 0);
}

test "canonical InputService preserves quick key and mouse taps and pointer values" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(input.module());

    try app.initialize();

    const win_entry = try app.services.getService("engine.input", 1);
    const win_input: *window.InputService = @ptrCast(@alignCast(@constCast(win_entry.api_ptr)));
    win_input.beginFrame();
    win_input.injectKey(@backingInt(input.KeyCode.key_w), true);
    win_input.injectKey(@backingInt(input.KeyCode.key_w), false);
    win_input.injectMouseButton(.right, true);
    win_input.injectMouseButton(.right, false);
    win_input.injectMouseMove(120.0, 80.0);
    win_input.injectMouseWheel(0.0, 2.0);

    try app.tick(1.0 / 60.0);

    const keys = app.resources.get(input.KeyInput).?;
    const mouse = app.resources.get(input.MouseInput).?;
    const motion = app.resources.get(input.AccumulatedMouseMotion).?;
    const scroll = app.resources.get(input.AccumulatedMouseScroll).?;

    try std.testing.expect(!keys.pressed(.key_w));
    try std.testing.expect(keys.justPressed(.key_w));
    try std.testing.expect(keys.justReleased(.key_w));
    try std.testing.expect(!mouse.pressed(.right));
    try std.testing.expect(mouse.justPressed(.right));
    try std.testing.expect(mouse.justReleased(.right));
    try std.testing.expectEqual([2]f32{ 120.0, 80.0 }, motion.position());
    try std.testing.expectEqual([2]f32{ 120.0, 80.0 }, motion.delta());
    try std.testing.expectEqual([2]f32{ 0.0, 2.0 }, scroll.delta());

    app.shutdown();
}

test "canonical input edges persist across fixed steps and held frames" {
    const EdgeCounter = struct {
        var count: usize = 0;

        fn observe(ctx: *engine.SystemContext) !void {
            const keys = ctx.resources.get(input.KeyInput) orelse return;
            if (keys.justPressed(.key_w)) count += 1;
        }
    };
    EdgeCounter.count = 0;

    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 0.01, .max_fixed_steps = 4 });
    defer app.deinit();
    try app.registerModule(window.module());
    try app.registerModule(input.module());
    try app.addSystem(.{
        .name = "test.observe_input_edge",
        .stage = .fixed_update,
        .run = EdgeCounter.observe,
    });
    try app.initialize();

    const win_entry = try app.services.getService("engine.input", 1);
    const win_input: *window.InputService = @ptrCast(@alignCast(@constCast(win_entry.api_ptr)));
    const keys = app.resources.get(input.KeyInput).?;

    win_input.beginFrame();
    win_input.injectKey(@backingInt(input.KeyCode.key_w), true);
    try app.tick(0.045);
    try std.testing.expect(keys.pressed(.key_w));
    try std.testing.expect(keys.justPressed(.key_w));
    try std.testing.expectEqual(@as(usize, 4), EdgeCounter.count);

    win_input.beginFrame();
    try app.tick(0.005);
    try std.testing.expect(keys.pressed(.key_w));
    try std.testing.expect(!keys.justPressed(.key_w));

    win_input.beginFrame();
    win_input.injectKey(@backingInt(input.KeyCode.key_w), false);
    try app.tick(0.005);
    try std.testing.expect(!keys.pressed(.key_w));
    try std.testing.expect(keys.justReleased(.key_w));
}

test "input recording replays ordered key taps, pointer values, and frame timing" {
    var source: window.InputService = .{};
    var recording = input.InputRecording.init(std.testing.allocator, &source);
    defer recording.deinit();

    source.beginFrame();
    source.injectKey(@backingInt(input.KeyCode.key_w), true);
    source.injectKey(@backingInt(input.KeyCode.key_w), false);
    source.injectMouseButton(.left, true);
    source.injectMouseButton(.left, false);
    source.injectMouseMove(24, 18);
    source.injectMouseWheel(0, 1.5);
    source.injectText("x");
    source.injectTextEditing("に", 1, 0);
    try recording.recordFrame(&source, 1.0 / 30.0);

    var target: window.InputService = .{};
    var playback = recording.playback();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 30.0), playback.step(&target).?, 1e-6);
    try std.testing.expect(!target.isKeyDown(@backingInt(input.KeyCode.key_w)));
    try std.testing.expect(target.wasKeyPressed(@backingInt(input.KeyCode.key_w)));
    try std.testing.expect(target.wasKeyReleased(@backingInt(input.KeyCode.key_w)));
    try std.testing.expect(target.wasMouseClicked(.left));
    try std.testing.expect(target.wasMouseReleased(.left));
    try std.testing.expectEqual([2]f32{ 24, 18 }, [2]f32{ target.mouse_x, target.mouse_y });
    try std.testing.expectEqual([2]f32{ 0, 1.5 }, [2]f32{ target.scroll_x, target.scroll_y });
    try std.testing.expectEqualStrings("x", target.last_text[0..target.last_text_len]);
    try std.testing.expectEqualStrings("に", target.text_editing[0..target.text_editing_len]);
    try std.testing.expectEqual(@as(i32, 1), target.text_editing_start);
    try std.testing.expectEqual(@as(i32, 0), target.text_editing_selection_len);
    try std.testing.expect(playback.step(&target) == null);

    playback.rewind();
    var replay_again: window.InputService = .{};
    try std.testing.expect(playback.step(&replay_again) != null);
    try std.testing.expect(replay_again.wasKeyPressed(@backingInt(input.KeyCode.key_w)));
}

test "IME preedit is separate from committed text, bounded at UTF-8 boundaries, and cleared each frame" {
    var service: window.InputService = .{};
    service.injectText("committed");
    service.injectTextEditing("に", 0, 1);
    try std.testing.expectEqualStrings("committed", service.last_text[0..service.last_text_len]);
    try std.testing.expectEqualStrings("に", service.text_editing[0..service.text_editing_len]);
    try std.testing.expectEqual(@as(i32, 0), service.text_editing_start);
    try std.testing.expectEqual(@as(i32, 1), service.text_editing_selection_len);

    var long_preedit: [66]u8 = undefined;
    @memset(long_preedit[0..63], 'a');
    @memcpy(long_preedit[63..66], "に");
    service.injectTextEditing(&long_preedit, -1, -1);
    try std.testing.expectEqual(@as(usize, 63), service.text_editing_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(service.text_editing[0..service.text_editing_len]));

    service.beginFrame();
    try std.testing.expectEqual(@as(usize, 0), service.text_editing_len);
    try std.testing.expectEqual(@as(i32, -1), service.text_editing_start);
    try std.testing.expectEqual(@as(i32, -1), service.text_editing_selection_len);
}

test "committed IME text keeps complete code points at every buffer boundary" {
    const committed = "\u{65e5}\u{1f600}\u{00e9}";
    for (0..committed.len + 1) |room| {
        var service: window.InputService = .{};
        const prefix_len = service.last_text.len - room;
        var prefix: [64]u8 = @splat('a');
        service.injectText(prefix[0..prefix_len]);
        service.injectText(committed);
        const result = service.last_text[0..service.last_text_len];
        try std.testing.expect(std.unicode.utf8ValidateSlice(result));
        try std.testing.expect(service.last_text_len <= service.last_text.len);
        const retained: usize = if (room >= 9) 9 else if (room >= 7) 7 else if (room >= 3) 3 else 0;
        try std.testing.expectEqual(prefix_len + retained, result.len);
        try std.testing.expectEqualSlices(u8, prefix[0..prefix_len], result[0..prefix_len]);
        // All retained bytes must be the original committed prefix.
        try std.testing.expectEqualSlices(u8, committed[0 .. result.len - prefix_len], result[prefix_len..]);
    }
}

test "IME recording distinguishes idle frames from explicit composition cancellation" {
    var source: window.InputService = .{};
    var recording = input.InputRecording.init(std.testing.allocator, &source);
    defer recording.deinit();
    source.injectTextEditing("\u{65e5}", 0, 1);
    try recording.recordFrame(&source, 0.01);
    source.beginFrame();
    try std.testing.expect(!source.text_editing_updated);
    try recording.recordFrame(&source, 0.02);
    source.beginFrame();
    source.injectTextEditing("", 0, 0);
    try std.testing.expect(source.text_editing_updated);
    try recording.recordFrame(&source, 0.03);

    var playback = input.InputPlayback{ .recording = &recording };
    var target: window.InputService = .{};
    try std.testing.expect(playback.step(&target) != null);
    try std.testing.expect(target.text_editing_updated);
    try std.testing.expectEqualStrings("\u{65e5}", target.text_editing[0..target.text_editing_len]);
    try std.testing.expect(playback.step(&target) != null);
    try std.testing.expect(!target.text_editing_updated);
    try std.testing.expectEqual(@as(usize, 0), target.text_editing_len);
    try std.testing.expect(playback.step(&target) != null);
    try std.testing.expect(target.text_editing_updated);
    try std.testing.expectEqual(@as(usize, 0), target.text_editing_len);
    try std.testing.expectEqual(@as(i32, 0), target.text_editing_start);
    playback.rewind();
    try std.testing.expect(playback.step(&target) != null);
    try std.testing.expect(target.text_editing_updated);
    try std.testing.expectEqualStrings("\u{65e5}", target.text_editing[0..target.text_editing_len]);
}

test "IME candidate area is independently set and cleared" {
    var service: window.InputService = .{};
    const area = window.TextInputArea{ .x = 24, .y = 40, .width = 180, .height = 28, .cursor_x = 62 };
    service.setTextInputArea(area);
    try std.testing.expectEqual(area, service.text_input_area.?);
    service.setTextInputArea(null);
    try std.testing.expect(service.text_input_area == null);
}

test "input recording restores gamepad state without replacing the active backend" {
    var source: window.InputService = .{};
    var source_gamepads: input.Gamepads = .{};
    source_gamepads.slots[0].connected = true;
    source_gamepads.slots[0].buttons.press(.south);
    source_gamepads.slots[0].axes[@backingInt(input.GamepadAxis.left_stick_x)] = 0.75;
    var recording = input.InputRecording.init(std.testing.allocator, &source);
    defer recording.deinit();
    try recording.recordFrameWithGamepads(&source, &source_gamepads, 0.02);

    const Backend = struct {
        fn poll(_: ?*anyopaque, _: *input.Gamepads) void {}
    };
    var destination: window.InputService = .{};
    var destination_gamepads: input.Gamepads = .{};
    destination_gamepads.backend = .{ .pollFn = Backend.poll };
    var playback = recording.playback();
    try std.testing.expect(playback.stepWithGamepads(&destination, &destination_gamepads) != null);
    try std.testing.expect(destination_gamepads.slots[0].connected);
    try std.testing.expect(destination_gamepads.slots[0].pressed(.south));
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), destination_gamepads.slots[0].axis(.left_stick_x), 1e-6);
    try std.testing.expect(destination_gamepads.backend != null);
    try std.testing.expect(destination_gamepads.replay_active);
    try std.testing.expect(playback.stepWithGamepads(&destination, &destination_gamepads) == null);
    try std.testing.expect(!destination_gamepads.replay_active);
    playback.rewind();
    try std.testing.expect(playback.stepWithGamepads(&destination, &destination_gamepads) != null);
    try std.testing.expect(destination_gamepads.replay_active);
    playback.stopWithGamepads(&destination_gamepads);
    try std.testing.expect(!destination_gamepads.replay_active);
    try std.testing.expect(destination_gamepads.backend != null);
}

test "input recording replays key auto-repeat without a press edge" {
    var source: window.InputService = .{};
    const key = @backingInt(input.KeyCode.backspace);
    source.injectKey(key, true);
    var recording = input.InputRecording.init(std.testing.allocator, &source);
    defer recording.deinit();
    source.beginFrame();
    source.injectKeyRepeat(key);
    source.injectKey(key, false);
    try recording.recordFrame(&source, 0.01);
    source.beginFrame();
    try recording.recordFrame(&source, 0.01);

    var target: window.InputService = .{};
    const keys: input.KeyInput = .{ .input = &target };
    var playback = recording.playback();
    try std.testing.expect(playback.step(&target) != null);
    try std.testing.expect(keys.justPressedOrRepeated(.backspace));
    try std.testing.expect(!keys.justPressed(.backspace));
    try std.testing.expect(!keys.pressed(.backspace));
    try std.testing.expect(playback.step(&target) != null);
    try std.testing.expect(!keys.justPressedOrRepeated(.backspace));
}
