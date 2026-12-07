const std = @import("std");
const input = @import("input");
const window = @import("window");
const a = input.advanced;
const Action = enum { Move, Interact, UseTool, Inventory, Pause, SelectTool };
const Map = a.Mapper(Action);

fn mapper() !Map {
    var map = try Map.init(.{ .{ .kind = .vector2, .normalize = true }, .{}, .{}, .{}, .{}, .{ .kind = .scalar } });
    _ = try map.addContext(.{});
    _ = try map.addContext(.{ .priority = 10, .active = false });
    try map.bind(.{ .action = .Move, .control = .{ .key = .key_d } });
    try map.bind(.{ .action = .Move, .control = .{ .key = .key_w }, .component = .y });
    try map.bind(.{ .action = .Move, .control = .{ .gamepad_axis = .{ .axis = .left_stick_x } }, .dead_zone = 0.2 });
    try map.bind(.{ .action = .Move, .control = .{ .gamepad_axis = .{ .axis = .left_stick_y } }, .dead_zone = 0.2, .component = .y, .invert = true });
    try map.bind(.{ .action = .UseTool, .control = .{ .mouse = .left } });
    try map.bind(.{ .action = .Interact, .control = .{ .key = .key_e } });
    try map.bind(.{ .action = .Interact, .control = .{ .gamepad_button = .{ .button = .south } } });
    try map.bind(.{ .action = .Inventory, .context = 1, .control = .{ .mouse = .left } });
    try map.bind(.{ .action = .SelectTool, .control = .wheel_y, .scale = 2 });
    map.saveDefaults();
    return map;
}

fn sample(map: *Map, device: *window.InputService, pads: *input.Gamepads, dt: f32) !void {
    const snapshot = a.Snapshot.capture(device, pads, true);
    try map.sample(&snapshot, dt);
}

test "advanced keyboard and gamepad produce the same typed actions and device notifications" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    device.injectKey(@backingInt(input.KeyCode.key_e), true);
    try sample(&map, &device, &pads, 0.01);
    try std.testing.expect(map.state(.Interact).value.button);
    try std.testing.expect(map.state(.Interact).pressed);
    device.beginFrame();
    device.releaseAll();
    try sample(&map, &device, &pads, 0.01);
    device.beginFrame();
    pads.slots[0].connected = true;
    pads.slots[0].instance_id = 12;
    pads.slots[0].buttons.press(.south);
    try sample(&map, &device, &pads, 0.01);
    try std.testing.expect(map.state(.Interact).value.button);
    try std.testing.expect(map.device_changed);
    try std.testing.expectEqual(@as(u8, 1), map.connections_changed);
    try std.testing.expectEqual(@as(u8, 0), map.active_device.gamepad);
    pads.slots[0].disconnect();
    try sample(&map, &device, &pads, 0.01);
    try std.testing.expect(map.state(.Interact).released);
    try std.testing.expect(!map.state(.Interact).value.button);
    try std.testing.expect(map.device_changed);
}

test "advanced analog dead zones invert normalize wheel and chords" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    pads.slots[0].connected = true;
    pads.slots[0].axes[0] = 0.1;
    try sample(&map, &device, &pads, 0);
    try std.testing.expectEqual(@as(f32, 0), map.state(.Move).value.vector2[0]);
    pads.slots[0].axes[0] = 1;
    pads.slots[0].axes[1] = -1;
    device.injectMouseWheel(0, -1);
    try sample(&map, &device, &pads, 0);
    const move = map.state(.Move).value.vector2;
    try std.testing.expectApproxEqAbs(@as(f32, 0.7071068), move[0], 0.0001);
    try std.testing.expectApproxEqAbs(move[0], move[1], 0.0001);
    try std.testing.expectEqual(@as(f32, -2), map.state(.SelectTool).value.scalar);
    try map.bind(.{ .action = .Pause, .control = .{ .key = .key_p }, .chord = .{ .key = .control_left } });
    device.beginFrame();
    device.injectKey(@backingInt(input.KeyCode.key_p), true);
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(!map.state(.Pause).value.button);
    device.beginFrame();
    device.injectKey(@backingInt(input.KeyCode.control_left), true);
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(map.state(.Pause).pressed);
}

test "advanced modal priority blocks gameplay and pass-through shares controls" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    device.injectMouseButton(.left, true);
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(map.state(.UseTool).pressed);
    try map.setContext(1, .{ .priority = 10 });
    try std.testing.expect(map.nextEvent() == null);
    device.beginFrame();
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(!map.state(.UseTool).value.button);
    try std.testing.expect(map.state(.Inventory).value.button);
    try map.setContext(1, .{ .priority = 10, .policy = .pass_through });
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(map.state(.UseTool).value.button);
    try std.testing.expect(map.state(.Inventory).value.button);
}

test "advanced quick taps survive zero fixed ticks and events drain once across multiple ticks" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    device.injectKey(@backingInt(input.KeyCode.key_e), true);
    device.injectKey(@backingInt(input.KeyCode.key_e), false);
    try sample(&map, &device, &pads, 0.01);
    try std.testing.expect(map.state(.Interact).pressed and map.state(.Interact).released);
    try std.testing.expect(!map.state(.Interact).value.button);
    device.beginFrame();
    try sample(&map, &device, &pads, 0.01);
    try std.testing.expectEqual(Map.Event{ .action = .Interact, .trigger = .pressed }, map.nextEvent().?);
    try std.testing.expectEqual(Map.Event{ .action = .Interact, .trigger = .released }, map.nextEvent().?);
    try std.testing.expect(map.nextEvent() == null);
    try std.testing.expect(map.nextEvent() == null);
}

test "advanced focus loss releases held state and deterministic held repeat" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    device.injectKey(@backingInt(input.KeyCode.key_e), true);
    try sample(&map, &device, &pads, 0.1);
    device.beginFrame();
    try sample(&map, &device, &pads, 0.31);
    try std.testing.expect(map.state(.Interact).held);
    try sample(&map, &device, &pads, 0.1);
    try std.testing.expect(map.state(.Interact).repeated);
    const lost = a.Snapshot.capture(&device, &pads, false);
    try map.sample(&lost, 0.01);
    try std.testing.expect(map.state(.Interact).released);
    try std.testing.expect(!map.state(.Interact).value.button);
}

test "advanced settings roundtrip defaults collision diagnostics and failure rollback" {
    var map = try mapper();
    const replacement: Map.Binding = .{ .action = .UseTool, .control = .{ .key = .key_e } };
    try std.testing.expect(map.conflict(replacement) != null);
    try map.rebind(4, replacement);
    const json = try map.saveSettings(std.testing.allocator);
    defer std.testing.allocator.free(json);
    map.resetDefaults();
    try std.testing.expect(map.bindings[4].control == .mouse);
    try map.loadSettings(std.testing.allocator, json);
    try std.testing.expect(map.bindings[4].control == .key);
    try std.testing.expectError(error.UnsupportedVersion, map.loadSettings(std.testing.allocator, "{\"version\":2,\"bindings\":[]}"));
    try std.testing.expect(map.bindings[4].control == .key);
    try std.testing.expectError(error.InvalidSlot, map.rebind(4, .{ .action = .UseTool, .control = .{ .gamepad_button = .{ .slot = 9, .button = .south } } }));
    try std.testing.expectEqual(replacement, map.bindings[4]);
    var collision_indices: [4]usize = undefined;
    const collision_count = map.conflicts(.{ .action = .Pause, .control = .{ .key = .key_e }, .chord = .{ .key = .control_left } }, &collision_indices);
    try std.testing.expect(collision_count >= 1);
}

test "advanced validates externally injected snapshots transactionally" {
    var map = try mapper();
    var snapshot: a.Snapshot = .{};
    snapshot.transition_count = snapshot.transitions.len + 1;
    try std.testing.expectError(error.InvalidSnapshot, map.sample(&snapshot, 0));
    try std.testing.expectEqual(@as(usize, 0), map.event_count);
    snapshot.transition_count = 1;
    snapshot.transitions[0] = .{ .index = snapshot.values.len, .down = true };
    try std.testing.expectError(error.InvalidSnapshot, map.sample(&snapshot, 0));
}

test "advanced event capacity fails atomically without losing pending input" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    for (0..Map.max_events / 2) |_| {
        device.beginFrame();
        device.injectKey(@backingInt(input.KeyCode.key_e), true);
        device.injectKey(@backingInt(input.KeyCode.key_e), false);
        try sample(&map, &device, &pads, 0);
    }
    try std.testing.expectEqual(Map.max_events, map.event_count);
    try std.testing.expectError(error.EventCapacity, sample(&map, &device, &pads, 0));
    try std.testing.expectEqual(Map.max_events, map.event_count);
    try std.testing.expect(!map.state(.Interact).value.button);
}

test "advanced activation policy require_release suppresses held buttons until released" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    device.injectMouseButton(.left, true);
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(map.state(.UseTool).value.button);

    try map.setContext(1, .{ .priority = 10, .activation = .require_release });
    device.beginFrame();
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(!map.state(.Inventory).value.button);

    device.beginFrame();
    device.injectMouseButton(.left, false);
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(!map.state(.Inventory).value.button);

    device.beginFrame();
    device.injectMouseButton(.left, true);
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(map.state(.Inventory).pressed);
    try std.testing.expect(map.state(.Inventory).value.button);
}

test "advanced exclusive context blocks all lower contexts and setContext is idempotent" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    device.injectKey(@backingInt(input.KeyCode.key_e), true);
    try sample(&map, &device, &pads, 0);
    try std.testing.expectEqual(@as(usize, 1), map.event_count);

    // Idempotent setContext does not clear queued events.
    try map.setContext(0, .{});
    try std.testing.expectEqual(@as(usize, 1), map.event_count);

    // Exclusive context 1 blocks context 0 even for unbound controls like key_e.
    try map.setContext(1, .{ .priority = 10, .policy = .exclusive });
    device.beginFrame();
    try sample(&map, &device, &pads, 0);
    try std.testing.expect(!map.state(.Interact).value.button);
}

test "advanced gamepad instance change resets held state for that slot" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    pads.slots[0].connected = true;
    pads.slots[0].instance_id = 1;
    pads.slots[0].buttons.press(.south);
    try sample(&map, &device, &pads, 0.5);
    try std.testing.expect(map.state(.Interact).held);

    // Swap to a different gamepad instance in the same slot with button still held.
    pads.slots[0].instance_id = 2;
    try sample(&map, &device, &pads, 0.01);
    try std.testing.expect(map.state(.Interact).pressed);
    try std.testing.expect(!map.state(.Interact).held);
}

test "advanced radial dead zone and button logical OR aggregation" {
    const RadialAction = enum { Move, Jump };
    const RadialMap = a.Mapper(RadialAction);
    var map = try RadialMap.init(.{
        .{ .kind = .vector2, .radial_dead_zone = 0.25 },
        .{ .kind = .button },
    });
    _ = try map.addContext(.{});
    try map.bind(.{ .action = .Move, .control = .{ .gamepad_axis = .{ .axis = .left_stick_x } } });
    try map.bind(.{ .action = .Move, .control = .{ .gamepad_axis = .{ .axis = .left_stick_y } }, .component = .y });
    try map.bind(.{ .action = .Jump, .control = .{ .key = .space }, .scale = 1 });
    try map.bind(.{ .action = .Jump, .control = .{ .key = .key_w }, .invert = true });

    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    pads.slots[0].connected = true;
    pads.slots[0].axes[0] = 0.15;
    pads.slots[0].axes[1] = 0.15;
    // Both opposite-sign button bindings pressed simultaneously should OR to true.
    device.injectKey(@backingInt(input.KeyCode.space), true);
    device.injectKey(@backingInt(input.KeyCode.key_w), true);
    const snap = a.Snapshot.capture(&device, &pads, true);
    try map.sample(&snap, 0);

    try std.testing.expectEqual(@as(f32, 0), map.state(.Move).value.vector2[0]);
    try std.testing.expectEqual(@as(f32, 0), map.state(.Move).value.vector2[1]);
    try std.testing.expect(map.state(.Jump).value.button);
}

test "advanced same-frame gamepad tap preserves pressed and released transitions" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    pads.slots[0].connected = true;
    pads.slots[0].instance_id = 7;
    pads.slots[0].buttons.press(.south);
    pads.slots[0].buttons.release(.south);

    try sample(&map, &device, &pads, 0.01);
    try std.testing.expect(map.state(.Interact).pressed);
    try std.testing.expect(map.state(.Interact).released);
    try std.testing.expect(!map.state(.Interact).value.button);
    try std.testing.expectEqual(a.Mapper(Action).Event{ .action = .Interact, .trigger = .pressed }, map.nextEvent().?);
    try std.testing.expectEqual(a.Mapper(Action).Event{ .action = .Interact, .trigger = .released }, map.nextEvent().?);
    try std.testing.expectEqual(@as(?a.Mapper(Action).Event, null), map.nextEvent());
}

test "advanced rebind capture suspends actions until captured control is released" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};

    map.beginRebindCapture();
    device.injectKey(@backingInt(input.KeyCode.key_e), true);
    try sample(&map, &device, &pads, 0.01);
    // Normal action firing is suspended while capturing.
    try std.testing.expect(!map.state(.Interact).pressed);
    try std.testing.expectEqual(@as(?a.Mapper(Action).Event, null), map.nextEvent());
    // Still held -> not completed yet.
    try std.testing.expectEqual(@as(?a.Control, null), map.pollRebindCapture());

    device.beginFrame();
    device.injectKey(@backingInt(input.KeyCode.key_e), false);
    try sample(&map, &device, &pads, 0.01);
    const captured = map.pollRebindCapture() orelse return error.ExpectedCapturedControl;
    try std.testing.expectEqual(a.Control{ .key = .key_e }, captured);
    try std.testing.expectEqual(@as(?a.Control, null), map.pollRebindCapture());

    // Cancel flow also works cleanly.
    map.beginRebindCapture();
    map.cancelRebindCapture();
    device.beginFrame();
    device.injectKey(@backingInt(input.KeyCode.key_e), true);
    try sample(&map, &device, &pads, 0.01);
    try std.testing.expect(map.state(.Interact).pressed);
}

test "advanced event ring buffer wraparound and drop_oldest overflow policy" {
    var map = try mapper();
    map.overflow_policy = .drop_oldest;
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};

    // Fill 200 events, drain 100 to advance event_head, then push 200 more to wrap around and overflow.
    for (0..100) |_| {
        device.beginFrame();
        device.injectKey(@backingInt(input.KeyCode.key_e), true);
        device.injectKey(@backingInt(input.KeyCode.key_e), false);
        try sample(&map, &device, &pads, 0.01);
    }
    try std.testing.expectEqual(@as(usize, 200), map.event_count);
    for (0..100) |_| {
        _ = map.nextEvent() orelse return error.ExpectedEvent;
    }
    try std.testing.expectEqual(@as(usize, 100), map.event_count);

    for (0..100) |_| {
        device.beginFrame();
        device.injectKey(@backingInt(input.KeyCode.key_e), true);
        device.injectKey(@backingInt(input.KeyCode.key_e), false);
        try sample(&map, &device, &pads, 0.01);
    }
    try std.testing.expectEqual(@as(usize, a.Mapper(Action).max_events), map.event_count);
    try std.testing.expectEqual(@as(usize, 44), map.dropped_events);
    try std.testing.expectEqual(a.Mapper(Action).Event{ .action = .Interact, .trigger = .pressed }, map.nextEvent().?);
}

test "advanced active_device switching ignores inactive and blocked contexts" {
    var map = try mapper();
    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};

    // Context 1 is inactive; pressing mouse left (bound in ctx 0 and ctx 1) uses ctx 0.
    // Add an inactive context 2 with a gamepad button and verify it does not switch active_device.
    const ctx2 = try map.addContext(.{ .priority = 20, .active = false });
    try map.bind(.{ .action = .Pause, .context = ctx2, .control = .{ .gamepad_button = .{ .button = .north } } });
    pads.slots[0].connected = true;
    pads.slots[0].instance_id = 3;
    pads.slots[0].buttons.press(.north);
    try sample(&map, &device, &pads, 0.01);
    try std.testing.expectEqual(a.Device.keyboard_mouse, map.active_device);
    try std.testing.expect(!map.device_changed);
}
