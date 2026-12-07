//! Headless consumer example for typed actions, modal contexts, and fixed-tick edges.
const std = @import("std");
const input = @import("input");
const window = @import("window");

const Action = enum { Move, Interact, UseTool, Inventory, Pause };
const Actions = input.advanced.Mapper(Action);

/// Demonstrates one action map accepting keyboard and gamepad input and a modal
/// inventory context consuming clicks before gameplay.
pub fn main() !void {
    var actions = try Actions.init(.{
        .{ .kind = .vector2, .normalize = true },
        .{},
        .{},
        .{},
        .{},
    });
    const gameplay = try actions.addContext(.{ .priority = 0 });
    const inventory = try actions.addContext(.{ .priority = 10, .active = false });
    try actions.bind(.{ .action = .Move, .context = gameplay, .control = .{ .key = .key_d }, .component = .x });
    try actions.bind(.{ .action = .Move, .context = gameplay, .control = .{ .gamepad_axis = .{ .axis = .left_stick_x } }, .component = .x, .dead_zone = 0.18 });
    try actions.bind(.{ .action = .Interact, .context = gameplay, .control = .{ .key = .key_e } });
    try actions.bind(.{ .action = .Interact, .context = gameplay, .control = .{ .gamepad_button = .{ .button = .south } } });
    try actions.bind(.{ .action = .UseTool, .context = gameplay, .control = .{ .mouse = .left } });
    try actions.bind(.{ .action = .Inventory, .context = inventory, .control = .{ .mouse = .left } });
    try actions.bind(.{ .action = .Pause, .context = gameplay, .control = .{ .key = .escape } });

    var device: window.InputService = .{};
    var pads: input.Gamepads = .{};
    device.injectKey(@backingInt(input.KeyCode.key_e), true);
    var frame = input.advanced.Snapshot.capture(&device, &pads, true);
    try actions.sample(&frame, 1.0 / 60.0);
    try std.testing.expect(actions.state(.Interact).value.button);

    // Drain edges at the next fixed-tick boundary; additional ticks cannot repeat them.
    while (actions.nextEvent()) |event| {
        if (event.action == .Interact and event.trigger == .pressed) std.debug.print("Interact\n", .{});
    }

    try actions.setContext(inventory, .{ .priority = 10, .active = true, .policy = .consume_controls });
    device.beginFrame();
    device.injectMouseButton(.left, true);
    frame = input.advanced.Snapshot.capture(&device, &pads, true);
    try actions.sample(&frame, 1.0 / 60.0);
    try std.testing.expect(actions.state(.Inventory).value.button);
    try std.testing.expect(!actions.state(.UseTool).value.button);
}
