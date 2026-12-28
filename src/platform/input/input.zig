//! Bevy-inspired ergonomic Input package (`official.input`), layered over
//! `window.InputService` with agnostic Gamepad / D-Pad / Axis support.
//!
//! Provides typed `KeyCode` (USB HID scancodes), `MouseButton`, `GamepadButton`
//! (including D-Pad, face buttons, bumpers, triggers, thumbsticks, touchpad),
//! `GamepadAxis`, `Gamepads`, generic `ButtonInput(T)`, and views over the active
//! window provider's canonical keyboard and pointer state.

const std = @import("std");
const engine = @import("engine");
const window = @import("window");

/// Device-independent action mapping, contexts, settings, and fixed-tick events.
pub const advanced = @import("advanced.zig");

/// Module owner identifier for `official.input`.
pub const MODULE_OWNER_ID: u64 = 2017;

/// Capability identifier provided by `official.input`.
pub const CAPABILITY_ID = "engine.input.state";

/// Provider identifier for `official.input`.
pub const PROVIDER_ID = "official.input";

/// Maximum simultaneous gamepads tracked by `Gamepads`.
pub const MAX_GAMEPADS: usize = 4;

/// Physical keyboard key codes aligned with USB HID / SDL3 scancodes (`0..255`).
pub const KeyCode = enum(u8) {
    key_a = 4,
    key_b = 5,
    key_c = 6,
    key_d = 7,
    key_e = 8,
    key_f = 9,
    key_g = 10,
    key_h = 11,
    key_i = 12,
    key_j = 13,
    key_k = 14,
    key_l = 15,
    key_m = 16,
    key_n = 17,
    key_o = 18,
    key_p = 19,
    key_q = 20,
    key_r = 21,
    key_s = 22,
    key_t = 23,
    key_u = 24,
    key_v = 25,
    key_w = 26,
    key_x = 27,
    key_y = 28,
    key_z = 29,

    digit_1 = 30,
    digit_2 = 31,
    digit_3 = 32,
    digit_4 = 33,
    digit_5 = 34,
    digit_6 = 35,
    digit_7 = 36,
    digit_8 = 37,
    digit_9 = 38,
    digit_0 = 39,

    enter = 40,
    escape = 41,
    backspace = 42,
    tab = 43,
    space = 44,

    f1 = 58,
    f2 = 59,
    f3 = 60,
    f4 = 61,
    f5 = 62,
    f6 = 63,
    f7 = 64,
    f8 = 65,
    f9 = 66,
    f10 = 67,
    f11 = 68,
    f12 = 69,

    home = 74,
    page_up = 75,
    delete = 76,
    end = 77,
    page_down = 78,
    arrow_right = 79,
    arrow_left = 80,
    arrow_down = 81,
    arrow_up = 82,

    control_left = 224,
    shift_left = 225,
    alt_left = 226,
    super_left = 227,
    control_right = 228,
    shift_right = 229,
    alt_right = 230,
    super_right = 231,
};

/// Mouse button identifiers matching `window.MouseButton`.
pub const MouseButton = enum(u8) {
    left = 0,
    right = 1,
    middle = 2,
};

/// Agnostic gamepad digital buttons (Xbox / PlayStation DualSense compatible).
pub const GamepadButton = enum(u8) {
    south = 0, // Cross (PS5) / A (Xbox)
    east = 1, // Circle (PS5) / B (Xbox)
    west = 2, // Square (PS5) / X (Xbox)
    north = 3, // Triangle (PS5) / Y (Xbox)
    select = 4, // Create / Share / Back
    mode = 5, // PS / Guide
    start = 6, // Options / Start
    left_thumb = 7, // L3
    right_thumb = 8, // R3
    left_bumper = 9, // L1 / LB
    right_bumper = 10, // R1 / RB
    dpad_up = 11,
    dpad_down = 12,
    dpad_left = 13,
    dpad_right = 14,
    touchpad = 15, // DualSense touchpad click
    left_trigger = 16, // L2 digital threshold
    right_trigger = 17, // R2 digital threshold
};

/// Agnostic gamepad analog axes (`[-1..1]` for sticks, `[0..1]` for triggers).
pub const GamepadAxis = enum(u8) {
    left_stick_x = 0,
    left_stick_y = 1,
    right_stick_x = 2,
    right_stick_y = 3,
    left_z = 4, // L2 analog
    right_z = 5, // R2 analog
};

/// Generic per-frame button state tracker (`pressed`, `justPressed`, `justReleased`),
/// inspired by `bevy_input::ButtonInput<T>`.
pub fn ButtonInput(comptime T: type) type {
    const cap: usize = if (T == KeyCode) 256 else std.enums.values(T).len;
    return struct {
        const Self = @This();

        down: [cap]bool = @splat(false),
        just_pressed: [cap]bool = @splat(false),
        just_released: [cap]bool = @splat(false),

        /// Clears single-frame `just_pressed` and `just_released` flags.
        pub fn beginFrame(self: *Self) void {
            @memset(&self.just_pressed, false);
            @memset(&self.just_released, false);
        }

        /// Records a press transition for `item`.
        pub fn press(self: *Self, item: T) void {
            const idx: usize = @backingInt(item);
            if (idx >= cap) return;
            if (!self.down[idx]) self.just_pressed[idx] = true;
            self.down[idx] = true;
        }

        /// Records a release transition for `item`.
        pub fn release(self: *Self, item: T) void {
            const idx: usize = @backingInt(item);
            if (idx >= cap) return;
            if (self.down[idx]) self.just_released[idx] = true;
            self.down[idx] = false;
        }

        /// Synchronizes `down` state for `item` from an external boolean source.
        pub fn setDown(self: *Self, item: T, is_down: bool) void {
            if (is_down) self.press(item) else self.release(item);
        }

        /// Returns `true` while `item` is held down.
        pub fn pressed(self: *const Self, item: T) bool {
            const idx: usize = @backingInt(item);
            return idx < cap and self.down[idx];
        }

        /// Returns `true` on the frame `item` transitioned from up to down.
        pub fn justPressed(self: *const Self, item: T) bool {
            const idx: usize = @backingInt(item);
            return idx < cap and self.just_pressed[idx];
        }

        /// Returns `true` on the frame `item` transitioned from down to up.
        pub fn justReleased(self: *const Self, item: T) bool {
            const idx: usize = @backingInt(item);
            return idx < cap and self.just_released[idx];
        }

        /// Returns `true` if any item in `items` is currently held down.
        pub fn anyPressed(self: *const Self, items: []const T) bool {
            for (items) |item| {
                if (self.pressed(item)) return true;
            }
            return false;
        }

        /// Returns `true` if any item in `items` was just pressed this frame.
        pub fn anyJustPressed(self: *const Self, items: []const T) bool {
            for (items) |item| {
                if (self.justPressed(item)) return true;
            }
            return false;
        }
    };
}

/// Read view over canonical keyboard state owned by the active `window.InputService`.
pub const KeyInput = WindowButtonInput(KeyCode);

/// Read view over canonical mouse-button state owned by the active `window.InputService`.
pub const MouseInput = WindowButtonInput(MouseButton);

/// Typed button-state view backed by the platform input service.
fn WindowButtonInput(comptime T: type) type {
    return struct {
        const Self = @This();

        input: *window.InputService,

        fn code(item: T) u8 {
            return @backingInt(item);
        }

        /// Returns whether this input is currently held.
        pub fn pressed(self: *const Self, item: T) bool {
            if (T == KeyCode) return self.input.isKeyDown(code(item));
            return self.input.isMouseDown(@fromBackingInt(@intCast(code(item))));
        }

        /// Returns whether this input was pressed since the provider's last `beginFrame`.
        pub fn justPressed(self: *const Self, item: T) bool {
            if (T == KeyCode) return self.input.wasKeyPressed(code(item));
            return self.input.wasMouseClicked(@fromBackingInt(@intCast(code(item))));
        }

        /// Returns whether this input was pressed, or auto-repeated by the platform while held, since the provider's
        /// last `beginFrame`. Mouse buttons do not repeat.
        pub fn justPressedOrRepeated(self: *const Self, item: T) bool {
            if (T == KeyCode) return self.input.wasKeyPressedOrRepeated(code(item));
            return self.justPressed(item);
        }

        /// Returns whether this input was released since the provider's last `beginFrame`.
        pub fn justReleased(self: *const Self, item: T) bool {
            if (T == KeyCode) return self.input.wasKeyReleased(code(item));
            return self.input.wasMouseReleased(@fromBackingInt(@intCast(code(item))));
        }

        /// Returns whether any input in `items` is currently held.
        pub fn anyPressed(self: *const Self, items: []const T) bool {
            for (items) |item| {
                if (self.pressed(item)) return true;
            }
            return false;
        }

        /// Returns whether any input in `items` was pressed this frame.
        pub fn anyJustPressed(self: *const Self, items: []const T) bool {
            for (items) |item| {
                if (self.justPressed(item)) return true;
            }
            return false;
        }

        /// Injects a press into the canonical platform input service.
        pub fn press(self: *Self, item: T) void {
            self.setDown(item, true);
        }

        /// Injects a release into the canonical platform input service.
        pub fn release(self: *Self, item: T) void {
            self.setDown(item, false);
        }

        /// Injects a state transition through the canonical platform input service.
        pub fn setDown(self: *Self, item: T, is_down: bool) void {
            if (T == KeyCode) {
                self.input.injectKey(code(item), is_down);
            } else {
                self.input.injectMouseButton(@fromBackingInt(@intCast(code(item))), is_down);
            }
        }

        /// Kept for source compatibility. Frame edges are owned by `InputService`.
        pub fn beginFrame(_: *Self) void {}
    };
}

/// Resource alias for gamepad `ButtonInput(GamepadButton)`.
pub const GamepadButtonInput = ButtonInput(GamepadButton);

/// Normalized finger contact on a controller touchpad (e.g., PS5 DualSense central touchpad).
pub const TouchpadFinger = struct {
    down: bool = false,
    x: f32 = 0.0,
    y: f32 = 0.0,
    pressure: f32 = 0.0,
};

/// State of a single connected or virtual gamepad slot.
pub const GamepadState = struct {
    connected: bool = false,
    instance_id: u32 = 0,
    name_buf: [96]u8 = @splat(0),
    name_len: usize = 0,
    buttons: GamepadButtonInput = .{},
    axes: [6]f32 = @splat(0.0),
    deadzone: f32 = 0.12,
    touchpad_fingers: [2]TouchpadFinger = @splat(.{}),
    touchpad_finger_count: u8 = 0,

    /// Returns the controller display name (e.g., `"DualSense Wireless Controller"`).
    pub fn name(self: *const GamepadState) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// Sets the controller display name.
    pub fn setName(self: *GamepadState, label: []const u8) void {
        const n = @min(label.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], label[0..n]);
        self.name_len = n;
    }

    /// Clears a disconnected device while preserving release edges for the current frame.
    pub fn disconnect(self: *GamepadState) void {
        for (std.enums.values(GamepadButton)) |button| self.buttons.release(button);
        self.connected = false;
        self.instance_id = 0;
        self.axes = @splat(0.0);
        self.touchpad_fingers = @splat(.{});
        self.touchpad_finger_count = 0;
        self.setName("");
    }

    /// Returns `true` while `btn` is held down.
    pub fn pressed(self: *const GamepadState, btn: GamepadButton) bool {
        return self.buttons.pressed(btn);
    }

    /// Returns `true` on the frame `btn` was pressed.
    pub fn justPressed(self: *const GamepadState, btn: GamepadButton) bool {
        return self.buttons.justPressed(btn);
    }

    /// Returns `true` on the frame `btn` was released.
    pub fn justReleased(self: *const GamepadState, btn: GamepadButton) bool {
        return self.buttons.justReleased(btn);
    }

    /// Returns deadzone-filtered analog axis value.
    pub fn axis(self: *const GamepadState, ax: GamepadAxis) f32 {
        const v = self.axes[@backingInt(ax)];
        return if (@abs(v) < self.deadzone) 0.0 else v;
    }

    /// Returns deadzone-filtered `[x, y]` for the left analog stick.
    pub fn leftStick(self: *const GamepadState) [2]f32 {
        return .{ self.axis(.left_stick_x), self.axis(.left_stick_y) };
    }

    /// Returns deadzone-filtered `[x, y]` for the right analog stick.
    pub fn rightStick(self: *const GamepadState) [2]f32 {
        return .{ self.axis(.right_stick_x), self.axis(.right_stick_y) };
    }

    /// Returns D-Pad vector `[x, y]` in `[-1..1]`.
    pub fn dpad(self: *const GamepadState) [2]f32 {
        var x: f32 = 0.0;
        var y: f32 = 0.0;
        if (self.pressed(.dpad_left)) x -= 1.0;
        if (self.pressed(.dpad_right)) x += 1.0;
        if (self.pressed(.dpad_up)) y += 1.0;
        if (self.pressed(.dpad_down)) y -= 1.0;
        return .{ x, y };
    }

    /// Returns the active touchpad finger at `idx` (`0..1`), or `null` if not touching.
    pub fn touchpadFinger(self: *const GamepadState, idx: usize) ?TouchpadFinger {
        if (idx >= self.touchpad_fingers.len) return null;
        const f = self.touchpad_fingers[idx];
        return if (f.down) f else null;
    }
};

/// VTable implemented by optional hardware gamepad providers (e.g., `official.input.sdl3`).
pub const GamepadBackendVTable = struct {
    ctx: ?*anyopaque = null,
    pollFn: *const fn (ctx: ?*anyopaque, gamepads: *Gamepads) void,
};

/// Resource managing up to `MAX_GAMEPADS` connected or simulated gamepads.
pub const Gamepads = struct {
    slots: [MAX_GAMEPADS]GamepadState = @splat(.{}),
    backend: ?GamepadBackendVTable = null,
    /// Set by input playback to keep a live hardware provider from overwriting recorded slots.
    replay_active: bool = false,

    /// Registers a hardware gamepad polling backend.
    pub fn setBackend(self: *Gamepads, backend: ?GamepadBackendVTable) void {
        self.backend = backend;
    }

    /// Returns the slot for `idx` if valid and connected.
    pub fn get(self: *const Gamepads, idx: usize) ?*const GamepadState {
        if (idx >= MAX_GAMEPADS or !self.slots[idx].connected) return null;
        return &self.slots[idx];
    }

    /// Returns the first connected gamepad slot, if any.
    pub fn firstConnected(self: *const Gamepads) ?*const GamepadState {
        for (&self.slots) |*s| {
            if (s.connected) return s;
        }
        return null;
    }

    /// Returns the number of currently connected gamepads.
    pub fn connectedCount(self: *const Gamepads) usize {
        var n: usize = 0;
        for (self.slots) |s| {
            if (s.connected) n += 1;
        }
        return n;
    }
};

/// Read view over pointer position and movement in the canonical window input service.
pub const AccumulatedMouseMotion = struct {
    input: *window.InputService,

    /// Returns pointer movement accumulated since the provider's last `beginFrame`.
    pub fn delta(self: *const @This()) [2]f32 {
        return .{ self.input.mouse_delta_x, self.input.mouse_delta_y };
    }

    /// Returns the current pointer position in logical window coordinates.
    pub fn position(self: *const @This()) [2]f32 {
        return .{ self.input.mouse_x, self.input.mouse_y };
    }
};

/// Read view over wheel movement in the canonical window input service.
pub const AccumulatedMouseScroll = struct {
    input: *window.InputService,

    /// Returns wheel movement accumulated since the provider's last `beginFrame`.
    pub fn delta(self: *const @This()) [2]f32 {
        return .{ self.input.scroll_x, self.input.scroll_y };
    }
};

/// Service (`engine.input.state/1`) holding pointers to the active input resources.
pub const BevyInputService = struct {
    keys: *KeyInput,
    mouse: *MouseInput,
    motion: *AccumulatedMouseMotion,
    scroll: *AccumulatedMouseScroll,
    gamepads: *Gamepads,
    win_input: ?*window.InputService = null,
};

/// Owned canonical keyboard and pointer frame recording for deterministic replay tests.
pub const InputRecording = struct {
    allocator: std.mem.Allocator,
    initial_keys: [256]bool,
    initial_mouse: [3]bool,
    initial_mouse_x: f32,
    initial_mouse_y: f32,
    frames: std.ArrayList(RecordedFrame) = .empty,

    const RecordedFrame = struct {
        raw_delta_s: f32,
        transitions: []window.InputTransition,
        repeated_keys: std.StaticBitSet(256),
        mouse_x: f32,
        mouse_y: f32,
        mouse_delta: [2]f32,
        scroll: [2]f32,
        modifiers: window.KeyModifiers,
        text: [64]u8,
        text_len: usize,
        text_editing: [64]u8,
        text_editing_len: usize,
        text_editing_start: i32,
        text_editing_selection_len: i32,
        text_editing_updated: bool,
        gamepads: ?[MAX_GAMEPADS]GamepadState = null,
    };

    /// Starts a recording from the current held-control baseline.
    pub fn init(allocator: std.mem.Allocator, input_service: *const window.InputService) InputRecording {
        return .{
            .allocator = allocator,
            .initial_keys = input_service.keys_down,
            .initial_mouse = input_service.mouse_down,
            .initial_mouse_x = input_service.mouse_x,
            .initial_mouse_y = input_service.mouse_y,
        };
    }

    /// Captures one canonical frame including ordered digital transitions and analog pointer data.
    pub fn recordFrame(self: *InputRecording, input_service: *const window.InputService, raw_delta_s: f32) !void {
        try self.recordFrameInternal(input_service, raw_delta_s, null);
    }

    /// Captures a frame and the current gamepad slot states, without recording backend pointers.
    pub fn recordFrameWithGamepads(self: *InputRecording, input_service: *const window.InputService, gamepads: *const Gamepads, raw_delta_s: f32) !void {
        try self.recordFrameInternal(input_service, raw_delta_s, gamepads.slots);
    }

    fn recordFrameInternal(self: *InputRecording, input_service: *const window.InputService, raw_delta_s: f32, gamepads: ?[MAX_GAMEPADS]GamepadState) !void {
        const transitions = try self.allocator.dupe(window.InputTransition, input_service.inputTransitions());
        errdefer self.allocator.free(transitions);
        var repeated_keys: std.StaticBitSet(256) = .empty;
        for (input_service.keys_repeated, 0..) |repeated, key| repeated_keys.setValue(key, repeated);
        try self.frames.append(self.allocator, .{
            .raw_delta_s = raw_delta_s,
            .transitions = transitions,
            .repeated_keys = repeated_keys,
            .mouse_x = input_service.mouse_x,
            .mouse_y = input_service.mouse_y,
            .mouse_delta = .{ input_service.mouse_delta_x, input_service.mouse_delta_y },
            .scroll = .{ input_service.scroll_x, input_service.scroll_y },
            .modifiers = input_service.modifiers,
            .text = input_service.last_text,
            .text_len = input_service.last_text_len,
            .text_editing = input_service.text_editing,
            .text_editing_len = input_service.text_editing_len,
            .text_editing_start = input_service.text_editing_start,
            .text_editing_selection_len = input_service.text_editing_selection_len,
            .text_editing_updated = input_service.text_editing_updated,
            .gamepads = gamepads,
        });
    }

    /// Releases all recorded frame storage.
    pub fn deinit(self: *InputRecording) void {
        for (self.frames.items) |frame| self.allocator.free(frame.transitions);
        self.frames.deinit(self.allocator);
    }

    /// Creates a replay cursor. The cursor is independent, so recordings can be replayed repeatedly.
    pub fn playback(self: *const InputRecording) InputPlayback {
        return .{ .recording = self };
    }
};

/// Playback cursor that injects recorded frames into a canonical window input service.
pub const InputPlayback = struct {
    recording: *const InputRecording,
    frame_index: usize = 0,
    initialized: bool = false,

    /// Applies the next frame and returns its raw delta, or null when the recording is exhausted.
    pub fn step(self: *InputPlayback, target: *window.InputService) ?f32 {
        return self.applyFrame(target, null);
    }

    /// Applies the next frame to canonical input and, when recorded, restores gamepad slots.
    pub fn stepWithGamepads(self: *InputPlayback, target: *window.InputService, gamepads: *Gamepads) ?f32 {
        return self.applyFrame(target, gamepads);
    }

    fn applyFrame(self: *InputPlayback, target: *window.InputService, gamepads_target: ?*Gamepads) ?f32 {
        if (self.frame_index >= self.recording.frames.items.len) {
            if (gamepads_target) |destination| destination.replay_active = false;
            return null;
        }
        if (!self.initialized) {
            target.keys_down = self.recording.initial_keys;
            target.mouse_down = self.recording.initial_mouse;
            target.mouse_x = self.recording.initial_mouse_x;
            target.mouse_y = self.recording.initial_mouse_y;
            self.initialized = true;
        }
        target.beginFrame();
        const frame = self.recording.frames.items[self.frame_index];
        for (frame.transitions) |transition| switch (transition.control) {
            .key => |key| target.injectKey(key, transition.down),
            .mouse => |button| target.injectMouseButton(button, transition.down),
        };
        // Written directly: a key that repeated and was released in the same frame is up by now.
        for (&target.keys_repeated, 0..) |*repeated, key| repeated.* = frame.repeated_keys.isSet(key);
        target.injectMouseMove(frame.mouse_x, frame.mouse_y);
        target.mouse_delta_x = frame.mouse_delta[0];
        target.mouse_delta_y = frame.mouse_delta[1];
        target.injectMouseWheel(frame.scroll[0], frame.scroll[1]);
        target.injectModifiers(frame.modifiers);
        target.injectText(frame.text[0..frame.text_len]);
        if (frame.text_editing_updated) target.injectTextEditing(
            frame.text_editing[0..frame.text_editing_len],
            frame.text_editing_start,
            frame.text_editing_selection_len,
        );
        if (gamepads_target) |destination| {
            if (frame.gamepads) |slots| {
                destination.slots = slots;
                destination.replay_active = true;
            } else {
                destination.replay_active = false;
            }
        }
        self.frame_index += 1;
        return frame.raw_delta_s;
    }

    /// Restarts playback from the first recorded frame.
    pub fn rewind(self: *InputPlayback) void {
        self.frame_index = 0;
        self.initialized = false;
    }

    /// Ends playback early and restores hardware gamepad polling on the next input update.
    pub fn stopWithGamepads(self: *InputPlayback, gamepads: *Gamepads) void {
        _ = self;
        gamepads.replay_active = false;
    }
};

/// `.pre_update` system that advances gamepad edges and polls the selected backend.
pub fn pollGamepadsSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(BevyInputService) orelse return;
    if (svc.gamepads.replay_active) return;
    for (&svc.gamepads.slots) |*slot| {
        slot.buttons.beginFrame();
    }

    if (svc.gamepads.backend) |be| {
        be.pollFn(be.ctx, svc.gamepads);
    }
}

/// Compatibility entry point. Keyboard, mouse and pointer input are already canonical;
/// this now advances only gamepad state.
pub fn syncInputSystem(ctx: *engine.SystemContext) !void {
    try pollGamepadsSystem(ctx);
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const win_input = window.inputService(app) orelse return error.MissingInputService;

    if (app.resources.contains(KeyInput) or
        app.resources.contains(MouseInput) or
        app.resources.contains(AccumulatedMouseMotion) or
        app.resources.contains(AccumulatedMouseScroll) or
        app.resources.contains(Gamepads) or
        app.resources.contains(BevyInputService)) return error.InputStateAlreadyRegistered;
    errdefer stopModule(raw_app);

    try app.resources.insert(KeyInput, .{ .input = win_input });
    try app.resources.insert(MouseInput, .{ .input = win_input });
    try app.resources.insert(AccumulatedMouseMotion, .{ .input = win_input });
    try app.resources.insert(AccumulatedMouseScroll, .{ .input = win_input });
    try app.resources.insert(Gamepads, .{});

    try app.resources.insert(BevyInputService, .{
        .keys = app.resources.get(KeyInput).?,
        .mouse = app.resources.get(MouseInput).?,
        .motion = app.resources.get(AccumulatedMouseMotion).?,
        .scroll = app.resources.get(AccumulatedMouseScroll).?,
        .gamepads = app.resources.get(Gamepads).?,
        .win_input = win_input,
    });
    const svc = app.resources.get(BevyInputService).?;

    try app.services.register(.{
        .capability = CAPABILITY_ID,
        .major_version = 1,
        .provider_id = PROVIDER_ID,
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(BevyInputService),
    });

    try app.scheduler.addSystem(.{
        .name = "input.gamepads.poll",
        .stage = .pre_update,
        .run = pollGamepadsSystem,
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(BevyInputService);
    _ = app.resources.remove(Gamepads);
    _ = app.resources.remove(AccumulatedMouseScroll);
    _ = app.resources.remove(AccumulatedMouseMotion);
    _ = app.resources.remove(MouseInput);
    _ = app.resources.remove(KeyInput);
}

/// Returns the `official.input` module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = PROVIDER_ID,
            .version = "0.2.0",
            .provides_capabilities = &.{"engine.input.state/1"},
            .required_capabilities = &.{"engine.input/1"},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
