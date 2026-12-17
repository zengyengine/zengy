const std = @import("std");

/// Player position in the 640 by 360 logical viewport.
pub const Player = struct {
    x: f32 = 312,
    y: f32 = 172,

    pub fn move(self: *Player, horizontal: f32, vertical: f32, seconds: f32) void {
        const distance = 160 * seconds / @max(1, @sqrt(horizontal * horizontal + vertical * vertical));
        self.x = std.math.clamp(self.x + horizontal * distance, 0, 624);
        self.y = std.math.clamp(self.y + vertical * distance, 28, 344);
    }
};

test "movement stays inside the viewport and preserves diagonal speed" {
    var player = Player{};
    player.move(1, 1, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 160), @sqrt((player.x - 312) * (player.x - 312) + (player.y - 172) * (player.y - 172)), 0.001);
    player.move(-1, 0, 10);
    try std.testing.expectEqual(@as(f32, 0), player.x);
}

const engine = @import("engine");
const input = @import("input");
const window = @import("window");
const Action = enum { move, inventory, next, use, save, load, sleep };
const Mapper = input.advanced.Mapper(Action);

/// Game-owned inventory. Closing the overlay preserves its selection and contents.
pub const Inventory = struct {
    open: bool = false,
    selected: usize = 0,
    session: @import("session.zig").Session = .{},
    save_requested: bool = false,
    load_requested: bool = false,
    watered: bool = false,
};

pub const Controls = struct {
    mapper: Mapper,
    pub fn init() !Controls {
        var mapper = try Mapper.init(.{ .{ .kind = .vector2, .normalize = true }, .{}, .{}, .{}, .{}, .{}, .{} });
        const context = try mapper.addContext(.{});
        inline for (.{ .key_d, .arrow_right, .key_a, .arrow_left, .key_s, .arrow_down, .key_w, .arrow_up }, 0..) |key, index| {
            try mapper.bind(.{ .action = .move, .context = context, .control = .{ .key = key }, .component = if (index < 4) .x else .y, .scale = if (index % 4 < 2) 1 else -1 });
        }
        try mapper.bind(.{ .action = .move, .control = .{ .gamepad_axis = .{ .axis = .left_stick_x } }, .component = .x, .dead_zone = 0.18 });
        try mapper.bind(.{ .action = .move, .control = .{ .gamepad_axis = .{ .axis = .left_stick_y } }, .component = .y, .dead_zone = 0.18 });
        try mapper.bind(.{ .action = .inventory, .control = .{ .key = .key_i } });
        try mapper.bind(.{ .action = .next, .control = .{ .key = .arrow_right } });
        try mapper.bind(.{ .action = .use, .control = .{ .key = .space } });
        try mapper.bind(.{ .action = .save, .control = .{ .key = .f5 } });
        try mapper.bind(.{ .action = .load, .control = .{ .key = .f9 } });
        try mapper.bind(.{ .action = .sleep, .control = .{ .key = .key_n } });
        try mapper.bind(.{ .action = .inventory, .control = .{ .gamepad_button = .{ .button = .north } } });
        try mapper.bind(.{ .action = .use, .control = .{ .gamepad_button = .{ .button = .south } } });
        try mapper.bind(.{ .action = .next, .control = .{ .gamepad_button = .{ .button = .east } } });
        return .{ .mapper = mapper };
    }
};

pub fn update(ctx: *engine.SystemContext) !void {
    const controls = ctx.resources.get(Controls) orelse return;
    const pads = ctx.resources.get(input.Gamepads) orelse return;
    const keyboard = ctx.resources.get(Keyboard) orelse return;
    const snapshot = input.advanced.Snapshot.capture(keyboard.device, pads, true);
    try controls.mapper.sample(&snapshot, ctx.dt);
    const inventory = ctx.resources.get(Inventory).?;
    while (controls.mapper.nextEvent()) |event| {
        if (event.trigger != .pressed) continue;
        switch (event.action) {
            .inventory => inventory.open = !inventory.open,
            .next => {
                if (inventory.open) inventory.selected = (inventory.selected + 1) % inventory.session.seeds.len;
            },
            .use => {
                if (inventory.open and inventory.session.seeds[inventory.selected] > 0) {
                    inventory.session.seeds[inventory.selected] -= 1;
                    inventory.session.planted[inventory.selected] +|= 1;
                    inventory.watered = true;
                }
            },
            .save => inventory.save_requested = true,
            .load => inventory.load_requested = true,
            .sleep => inventory.session.day +|= 1,
            .move => {},
        }
    }
    if (inventory.open) return;
    const movement = controls.mapper.state(.move).value.vector2;
    var players = try ctx.query(.{ .write = .{Player} });
    defer players.deinit();
    while (players.next()) |row| row.write(Player).move(movement[0], movement[1], ctx.dt);
}

pub const Keyboard = struct { device: *const window.InputService };

test "inventory consumes navigation and preserves planted seeds after reopening" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    var device: window.InputService = .{};
    try app.resources.insert(Keyboard, .{ .device = &device });
    try app.resources.insert(input.Gamepads, .{});
    try app.resources.insert(Controls, try Controls.init());
    try app.resources.insert(Inventory, .{});
    try app.scheduler.addSystem(.{ .name = "starter.gameplay", .stage = .update, .run = update });
    try app.initialize();
    defer app.shutdown();
    const entity = try app.world.spawn();
    try app.world.set(entity, Player, .{});
    device.injectKey(@backingInt(input.KeyCode.key_d), true);
    try app.tick(0.05);
    const moved = app.world.getConst(entity, Player).?.x;
    try std.testing.expect(moved > 312);
    device.beginFrame();
    device.injectKey(@backingInt(input.KeyCode.key_i), true);
    device.injectKey(@backingInt(input.KeyCode.arrow_right), true);
    device.injectKey(@backingInt(input.KeyCode.space), true);
    try app.tick(0.05);
    const inventory = app.resources.get(Inventory).?;
    try std.testing.expectEqual(@as(usize, 1), inventory.selected);
    try std.testing.expectEqual(@as(u8, 5), inventory.session.seeds[1]);
    try std.testing.expectEqual(moved, app.world.getConst(entity, Player).?.x);
    for (0..2) |_| {
        device.beginFrame();
        device.releaseAll();
        try app.tick(0.05);
        device.beginFrame();
        device.injectKey(@backingInt(input.KeyCode.key_i), true);
        try app.tick(0.05);
    }
    try std.testing.expect(inventory.open);
    try std.testing.expectEqual(@as(u8, 1), inventory.session.planted[1]);
    device.beginFrame();
    device.releaseAll();
    try app.tick(0.05);
    device.beginFrame();
    device.injectKey(@backingInt(input.KeyCode.key_i), true);
    const pads = app.resources.get(input.Gamepads).?;
    pads.slots[0].connected = true;
    pads.slots[0].instance_id = 12;
    pads.slots[0].axes[@backingInt(input.GamepadAxis.left_stick_x)] = 1;
    try app.tick(0.05);
    try std.testing.expect(app.world.getConst(entity, Player).?.x > moved);
}

test {
    _ = @import("session.zig");
    _ = @import("hotbar.zig");
}
