//! Explicit, main-thread action mapping over canonical input. No device polling or
//! scheduler registration occurs here. Sample once after device polling and UI input,
//! then read frame state and drain queued edges at fixed simulation boundaries.
const std = @import("std");
const raw = @import("input.zig");
const window = @import("window");

/// Action output shape; scalar and vector values are dimensionless.
pub const Kind = enum { button, scalar, vector2 };
/// Tagged, typed action output. Digital activation uses a nonzero value.
pub const Value = union(Kind) { button: bool, scalar: f32, vector2: [2]f32 };
/// Device family used for prompt switching; a gamepad includes its slot.
pub const Device = union(enum) { keyboard_mouse, gamepad: u8 };
/// Physical control identity. Gamepad slots are stable only during a connection.
pub const Control = union(enum) {
    key: raw.KeyCode,
    mouse: raw.MouseButton,
    wheel_x,
    wheel_y,
    gamepad_button: struct { slot: u8 = 0, button: raw.GamepadButton },
    gamepad_axis: struct { slot: u8 = 0, axis: raw.GamepadAxis },

        fn index(self: Control) usize {
            return switch (self) {
                .key => |v| @backingInt(v),
                .mouse => |v| 256 + @as(usize, @backingInt(v)),
                .wheel_x => 259,
                .wheel_y => 260,
                .gamepad_button => |v| 261 + @as(usize, v.slot) * 24 + @as(usize, @backingInt(v.button)),
                .gamepad_axis => |v| 279 + @as(usize, v.slot) * 24 + @as(usize, @backingInt(v.axis)),
            };
        }

        fn fromIndex(idx: usize) ?Control {
            if (idx < 256) {
                const key = std.enums.fromInt(raw.KeyCode, idx) orelse return null;
                return .{ .key = key };
            }
            if (idx < 259) {
                const button = std.enums.fromInt(raw.MouseButton, idx - 256) orelse return null;
                return .{ .mouse = button };
            }
            if (idx == 259) return .wheel_x;
            if (idx == 260) return .wheel_y;
            if (idx < control_count) {
                const slot = (idx - 261) / 24;
                const rem = (idx - 261) % 24;
                if (rem < 18) {
                    const button = std.enums.fromInt(raw.GamepadButton, rem) orelse return null;
                    return .{ .gamepad_button = .{ .slot = @intCast(slot), .button = button } };
                } else {
                    const axis = std.enums.fromInt(raw.GamepadAxis, rem - 18) orelse return null;
                    return .{ .gamepad_axis = .{ .slot = @intCast(slot), .axis = axis } };
                }
            }
            return null;
        }
};
const control_count = 261 + raw.MAX_GAMEPADS * 24;

/// Immutable, pointer-free frame suitable for injection/replay. Focus is supplied
/// by the application because canonical device state does not own window focus.
pub const Snapshot = struct {
    values: [control_count]f32 = @splat(0),
    transitions: [520]struct { index: usize, down: bool } = undefined,
    transition_count: usize = 0,
    connected: [raw.MAX_GAMEPADS]bool = @splat(false),
    instances: [raw.MAX_GAMEPADS]u32 = @splat(0),
    focused: bool = true,

    /// Copies canonical state without polling. Disconnected slots and unfocused
    /// controls are neutral. Gamepad axes remain raw for per-binding dead zones.
    pub fn capture(input: *const window.InputService, pads: *const raw.Gamepads, focused: bool) Snapshot {
        var result: Snapshot = .{ .focused = focused };
        for (pads.slots, 0..) |pad, slot| {
            result.connected[slot] = pad.connected;
            result.instances[slot] = pad.instance_id;
            if (!focused or !pad.connected) continue;
            for (pad.buttons.down, 0..) |down, b| result.values[261 + slot * 24 + b] = if (down) 1 else 0;
            for (pad.axes, 0..) |value, a| result.values[279 + slot * 24 + a] = if (std.math.isFinite(value)) std.math.clamp(value, -1, 1) else 0;
            for (pad.buttons.just_pressed, 0..) |jp, b| {
                const idx = 261 + slot * 24 + b;
                if (jp and result.transition_count < result.transitions.len) {
                    result.transitions[result.transition_count] = .{ .index = idx, .down = true };
                    result.transition_count += 1;
                }
                if (pad.buttons.just_released[b] and result.transition_count < result.transitions.len) {
                    result.transitions[result.transition_count] = .{ .index = idx, .down = false };
                    result.transition_count += 1;
                }
            }
        }
        if (!focused) return result;
        for (input.keys_down, 0..) |down, i| result.values[i] = if (down) 1 else 0;
        for (input.mouse_down, 0..) |down, i| result.values[256 + i] = if (down) 1 else 0;
        result.values[259] = if (std.math.isFinite(input.scroll_x)) input.scroll_x else 0;
        result.values[260] = if (std.math.isFinite(input.scroll_y)) input.scroll_y else 0;
        for (input.inputTransitions()) |edge| {
            const index: usize = switch (edge.control) {
                .key => |key| key,
                .mouse => |button| 256 + @as(usize, @backingInt(button)),
            };
            result.transitions[result.transition_count] = .{ .index = index, .down = edge.down };
            result.transition_count += 1;
        }
        return result;
    }

    /// Rejects malformed externally injected snapshots before array access.
    pub fn validate(self: *const Snapshot) !void {
        if (self.transition_count > self.transitions.len) return error.InvalidSnapshot;
        for (self.values) |value| if (!std.math.isFinite(value)) return error.InvalidSnapshot;
        for (self.transitions[0..self.transition_count]) |edge| if (edge.index >= control_count) return error.InvalidSnapshot;
    }
};

/// Controls whether a newly activated context accepts already-held inputs
/// immediately or waits until those controls are released first.
pub const ActivationPolicy = enum { immediate, require_release };
/// Controls how an active context interacts with lower-priority contexts.
pub const ContextPolicy = enum { pass_through, consume_controls, exclusive };
/// Controls how Mapper handles event queue overflow when max_events is reached.
pub const OverflowPolicy = enum { error_on_full, drop_oldest };
/// Priority ties use context registration order.
pub const Context = struct {
    priority: i32 = 0,
    active: bool = true,
    policy: ContextPolicy = .consume_controls,
    activation: ActivationPolicy = .immediate,
};
/// Per-action analog policy and deterministic held/repeat timing in seconds.
pub const ActionSpec = struct {
    kind: Kind = .button,
    normalize: bool = false,
    radial_dead_zone: f32 = 0,
    held_delay: f32 = 0.4,
    repeat_interval: f32 = 0.1,
};
/// Transition notification. Held fires once at held_delay; repeat fires at most
/// once per sample, starting one repeat_interval after held_delay (no catch-up).
pub const Trigger = enum { pressed, released, held, repeat };

/// Creates a bounded, allocation-free mapper keyed by a dense application enum.
/// Action enum names are persistent settings IDs: keep them stable across saves.
/// The caller owns this value and all scheduling; no callbacks survive its lifetime.
pub fn Mapper(comptime Action: type) type {
    const fields = @typeInfo(Action).@"enum".field_names;
    for (fields, 0..) |_, i| if (@backingInt(@field(Action, fields[i])) != i) @compileError("Action must be a dense enum starting at zero");
    const count = fields.len;
    return struct {
        const Self = @This();
        /// Maximum configured bindings, including inactive contexts.
        pub const max_bindings = 128;
        /// Maximum contexts. Their array indices are persistent settings IDs.
        pub const max_contexts = 16;
        /// Maximum queued fixed-tick notifications; sample fails transactionally on overflow.
        pub const max_events = 256;
        /// One physical control contributes to an action; vector bindings select x/y.
        /// Optional chord reserves both controls in a consuming context.
        pub const Binding = struct {
            action: Action,
            context: u8 = 0,
            control: Control,
            chord: ?Control = null,
            component: enum { x, y } = .x,
            dead_zone: f32 = 0,
            scale: f32 = 1,
            invert: bool = false,
        };
        /// Frame state stays readable until the next successful sample.
        pub const State = struct {
            value: Value,
            pressed: bool = false,
            released: bool = false,
            held: bool = false,
            repeated: bool = false,
        };
        /// Ordered notification, removed exactly once by nextEvent.
        pub const Event = struct { action: Action, trigger: Trigger };
        /// Versioned settings payload; loading never changes action specifications.
        pub const Settings = struct { version: u32 = 1, bindings: []const Binding };

        specs: [count]ActionSpec,
        contexts: [max_contexts]Context = @splat(.{ .active = false }),
        context_count: usize = 0,
        just_activated: [max_contexts]bool = @splat(false),
        suppressed: [max_contexts][control_count]bool = @splat(@splat(false)),
        bindings: [max_bindings]Binding = undefined,
        binding_count: usize = 0,
        defaults: [max_bindings]Binding = undefined,
        default_count: usize = 0,
        states: [count]State = undefined,
        durations: [count]f32 = @splat(0),
        repeat_at: [count]f32 = @splat(0),
        events: [max_events]Event = undefined,
        event_head: usize = 0,
        event_count: usize = 0,
        overflow_policy: OverflowPolicy = .error_on_full,
        dropped_events: usize = 0,
        rebind_state: union(enum) { idle, waiting_press, waiting_release: Control, completed: Control } = .idle,
        active_device: Device = .keyboard_mouse,
        /// Reset every sample; true when prompt device family or slot changes.
        device_changed: bool = false,
        /// Reset every sample; bit i reports connection or instance changes in slot i.
        connections_changed: u8 = 0,
        previous: Snapshot = .{},

        /// Validates timing and initializes neutral output. No heap ownership.
        pub fn init(specs: [count]ActionSpec) !Self {
            var self: Self = .{ .specs = specs };
            for (specs, 0..) |spec, i| {
                if (!std.math.isFinite(spec.held_delay) or spec.held_delay < 0 or !std.math.isFinite(spec.repeat_interval) or spec.repeat_interval <= 0) return error.InvalidTiming;
                if (!std.math.isFinite(spec.radial_dead_zone) or spec.radial_dead_zone < 0 or spec.radial_dead_zone >= 1) return error.InvalidModifier;
                self.states[i] = .{ .value = neutral(spec.kind) };
            }
            return self;
        }

        /// Registers a context and returns its persistent numeric ID.
        pub fn addContext(self: *Self, context: Context) !u8 {
            if (self.context_count == max_contexts) return error.ContextCapacity;
            const id = self.context_count;
            self.contexts[id] = context;
            if (context.active and context.activation == .require_release) {
                self.just_activated[id] = true;
            }
            self.context_count += 1;
            return @intCast(id);
        }

        /// Changes context policy. Idempotent if the context is unchanged.
        /// Pending events are discarded when a context changes so a modal opened
        /// before the next fixed tick cannot leak a previously queued tool press.
        /// Resample after changes before reading frame values.
        pub fn setContext(self: *Self, id: u8, context: Context) !void {
            if (id >= self.context_count) return error.InvalidContext;
            if (std.meta.eql(self.contexts[id], context)) return;
            const was_active = self.contexts[id].active;
            self.contexts[id] = context;
            if (!was_active and context.active and context.activation == .require_release) {
                self.just_activated[id] = true;
            } else if (!context.active) {
                self.just_activated[id] = false;
                self.suppressed[id] = @splat(false);
            }
            self.event_count = 0;
        }

        fn validate(self: *const Self, binding: Binding) !void {
            if (binding.context >= self.context_count) return error.InvalidContext;
            if (!std.math.isFinite(binding.scale) or !std.math.isFinite(binding.dead_zone) or binding.dead_zone < 0 or binding.dead_zone >= 1) return error.InvalidModifier;
            for ([_]?Control{ binding.control, binding.chord }) |maybe| {
                if (maybe) |control| switch (control) {
                    .gamepad_axis => |v| {
                        if (v.slot >= raw.MAX_GAMEPADS) return error.InvalidSlot;
                    },
                    .gamepad_button => |v| {
                        if (v.slot >= raw.MAX_GAMEPADS) return error.InvalidSlot;
                    },
                    else => {},
                };
            }
        }

        /// Appends a validated binding. Shared controls are legal; conflict reports
        /// are advisory because pass-through and alternative mappings are useful.
        pub fn bind(self: *Self, binding: Binding) !void {
            try self.validate(binding);
            if (self.binding_count == max_bindings) return error.BindingCapacity;
            self.bindings[self.binding_count] = binding;
            self.binding_count += 1;
        }

        /// Replaces one binding without mutating defaults. On error nothing changes.
        pub fn rebind(self: *Self, index: usize, binding: Binding) !void {
            if (index >= self.binding_count) return error.InvalidBinding;
            try self.validate(binding);
            self.bindings[index] = binding;
            self.event_count = 0;
        }

        /// Reports another action using the same control in an active context.
        pub fn conflict(self: *const Self, binding: Binding) ?usize {
            for (self.bindings[0..self.binding_count], 0..) |other, i| {
                if (other.action != binding.action and self.contexts[other.context].active and other.control.index() == binding.control.index()) return i;
            }
            return null;
        }

        /// Writes indices of every configured binding that overlaps this mapping
        /// by primary control or chord in an active context. Returns the full count;
        /// entries beyond `out.len` are omitted. Same-action alternatives are allowed
        /// and are excluded from conflict reports.
        pub fn conflicts(self: *const Self, binding: Binding, out: []usize) usize {
            var found: usize = 0;
            for (self.bindings[0..self.binding_count], 0..) |other, i| {
                if (other.action == binding.action or !self.contexts[other.context].active) continue;
                const overlaps = overlapsControl(binding.control, other.control) or
                    (binding.chord != null and (overlapsControl(binding.chord.?, other.control) or (other.chord != null and overlapsControl(binding.chord.?, other.chord.?)))) or
                    (other.chord != null and overlapsControl(binding.control, other.chord.?));
                if (!overlaps) continue;
                if (found < out.len) out[found] = i;
                found += 1;
            }
            return found;
        }

        /// Saves the current mappings as application defaults.
        pub fn saveDefaults(self: *Self) void {
            self.defaults = self.bindings;
            self.default_count = self.binding_count;
        }

        /// Restores application defaults and cancels queued notifications.
        pub fn resetDefaults(self: *Self) void {
            self.bindings = self.defaults;
            self.binding_count = self.default_count;
            self.event_count = 0;
        }

        /// Allocates JSON settings; caller frees with allocator. No file I/O.
        pub fn saveSettings(self: *const Self, allocator: std.mem.Allocator) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Settings{ .bindings = self.bindings[0..self.binding_count] }, .{});
        }

        /// Parses/validates settings before publishing. Parse failure, invalid
        /// contexts, unsupported versions and OOM preserve the previous mappings.
        pub fn loadSettings(self: *Self, allocator: std.mem.Allocator, json: []const u8) !void {
            const parsed = try std.json.parseFromSlice(Settings, allocator, json, .{});
            defer parsed.deinit();
            const settings = parsed.value;
            if (settings.version != 1) return error.UnsupportedVersion;
            if (settings.bindings.len > max_bindings) return error.BindingCapacity;
            for (settings.bindings) |binding| try self.validate(binding);
            @memcpy(self.bindings[0..settings.bindings.len], settings.bindings);
            self.binding_count = settings.bindings.len;
            self.event_count = 0;
        }

        /// Reads typed action state repeatedly without consuming fixed-tick edges.
        pub fn state(self: *const Self, action: Action) State {
            return self.states[@backingInt(action)];
        }

        /// Pops the oldest event in O(1) time. Drain once at a fixed-tick boundary;
        /// subsequent ticks see held values but cannot observe these notifications again.
        pub fn nextEvent(self: *Self) ?Event {
            if (self.event_count == 0) return null;
            const result = self.events[self.event_head];
            self.event_head = (self.event_head + 1) % max_events;
            self.event_count -= 1;
            return result;
        }

        /// Begins an explicit rebind capture flow, suspending normal action firing
        /// until a new control is pressed and released, or cancelled.
        pub fn beginRebindCapture(self: *Self) void {
            self.rebind_state = .waiting_press;
        }

        /// Polls the rebind capture flow. Returns the captured Control once it has
        /// been pressed and released, and resets the capture state to idle.
        pub fn pollRebindCapture(self: *Self) ?Control {
            switch (self.rebind_state) {
                .completed => |ctrl| {
                    self.rebind_state = .idle;
                    return ctrl;
                },
                else => return null,
            }
        }

        /// Cancels an active rebind capture flow and resumes normal action firing.
        pub fn cancelRebindCapture(self: *Self) void {
            self.rebind_state = .idle;
        }

        /// Evaluates exactly one canonical/injected frame. dt is unscaled frame
        /// seconds. Queue overflow and invalid dt leave the entire mapper unchanged.
        pub fn sample(self: *Self, snapshot: *const Snapshot, dt: f32) !void {
            if (!std.math.isFinite(dt) or dt < 0) return error.InvalidDelta;
            try snapshot.validate();
            var next = self.*;
            try next.sampleInternal(snapshot, dt);
            self.* = next;
        }

        fn emit(self: *Self, i: usize, trigger: Trigger) !void {
            if (self.event_count == max_events) {
                switch (self.overflow_policy) {
                    .error_on_full => return error.EventCapacity,
                    .drop_oldest => {
                        self.event_head = (self.event_head + 1) % max_events;
                        self.event_count -= 1;
                        self.dropped_events += 1;
                    },
                }
            }
            const tail = (self.event_head + self.event_count) % max_events;
            self.events[tail] = .{ .action = @fromBackingInt(@intCast(i)), .trigger = trigger };
            self.event_count += 1;
            switch (trigger) {
                .pressed => self.states[i].pressed = true,
                .released => self.states[i].released = true,
                .held => self.states[i].held = true,
                .repeat => self.states[i].repeated = true,
            }
        }

        fn sampleInternal(self: *Self, snapshot: *const Snapshot, dt: f32) !void {
            self.device_changed = false;
            self.connections_changed = 0;
            for (snapshot.connected, 0..) |connected, i| {
                if (connected != self.previous.connected[i] or snapshot.instances[i] != self.previous.instances[i]) self.connections_changed |= @as(u8, 1) << @intCast(i);
                if (connected and snapshot.instances[i] != self.previous.instances[i] and (self.previous.connected[i] or self.previous.instances[i] != 0)) {
                    for (self.bindings[0..self.binding_count]) |binding| {
                        if (controlSlot(binding.control) == i or (binding.chord != null and controlSlot(binding.chord.?) == i)) {
                            const a = @backingInt(binding.action);
                            self.states[a].value = neutral(self.specs[a].kind);
                            self.durations[a] = 0;
                            self.repeat_at[a] = 0;
                        }
                    }
                }
            }
            for (&self.states) |*s| {
                s.pressed = false;
                s.released = false;
                s.held = false;
                s.repeated = false;
            }
            if (self.rebind_state != .idle) {
                if (snapshot.focused) {
                    switch (self.rebind_state) {
                        .waiting_press => {
                            var captured: ?Control = null;
                            for (snapshot.transitions[0..snapshot.transition_count]) |edge| {
                                if (edge.down) {
                                    if (Control.fromIndex(edge.index)) |ctrl| {
                                        captured = ctrl;
                                        break;
                                    }
                                }
                            }
                            if (captured == null) {
                                for (snapshot.values, 0..) |val, idx| {
                                    if (@abs(val) > 0.5 and @abs(self.previous.values[idx]) <= 0.5) {
                                        if (Control.fromIndex(idx)) |ctrl| {
                                            captured = ctrl;
                                            break;
                                        }
                                    }
                                }
                            }
                            if (captured) |ctrl| {
                                if (@abs(snapshot.values[ctrl.index()]) <= 0.5) {
                                    self.rebind_state = .{ .completed = ctrl };
                                } else {
                                    self.rebind_state = .{ .waiting_release = ctrl };
                                }
                            }
                        },
                        .waiting_release => |ctrl| {
                            if (@abs(snapshot.values[ctrl.index()]) <= 0.5) {
                                self.rebind_state = .{ .completed = ctrl };
                            }
                        },
                        .completed, .idle => {},
                    }
                }
                self.previous = snapshot.*;
                return;
            }
            var values = snapshot.values;
            if (!snapshot.focused) @memset(&values, 0);
            // Reconstruct the keyboard/mouse baseline then replay transitions so a
            // complete tap between samples is delivered as press followed by release.
            var t = snapshot.transition_count;
            while (t > 0) {
                t -= 1;
                const edge = snapshot.transitions[t];
                if (snapshot.focused) values[edge.index] = if (edge.down) 0 else 1;
            }
            for (0..self.context_count) |c| {
                if (!self.just_activated[c]) continue;
                self.just_activated[c] = false;
                for (self.bindings[0..self.binding_count]) |binding| {
                    if (binding.context != c) continue;
                    const idx = binding.control.index();
                    if (@abs(values[idx]) > binding.dead_zone) self.suppressed[c][idx] = true;
                    if (binding.chord) |chord| {
                        const cidx = chord.index();
                        if (values[cidx] != 0) self.suppressed[c][cidx] = true;
                    }
                }
            }
            try self.evaluate(&values);
            if (snapshot.focused) for (snapshot.transitions[0..snapshot.transition_count]) |edge| {
                values[edge.index] = if (edge.down) 1 else 0;
                try self.evaluate(&values);
            };
            for (self.specs, 0..) |spec, i| {
                if (active(self.states[i].value)) {
                    const old_duration = self.durations[i];
                    self.durations[i] += dt;
                    if (self.durations[i] >= spec.held_delay and (old_duration < spec.held_delay or self.states[i].pressed)) try self.emit(i, .held);
                    if (self.durations[i] >= self.repeat_at[i]) {
                        try self.emit(i, .repeat);
                        self.repeat_at[i] = self.durations[i] + spec.repeat_interval;
                    }
                }
            }
            // Ignore neutralization/disconnection as activity. Analog noise below
            // the configured binding dead zone cannot switch prompt devices.
            // Only consider bindings in active, unblocked contexts.
            var blocked_dev: [control_count]bool = @splat(false);
            var visited_dev: [max_contexts]bool = @splat(false);
            for (0..self.context_count) |_| {
                var selected: ?usize = null;
                for (self.contexts[0..self.context_count], 0..) |context, i| {
                    if (!context.active or visited_dev[i]) continue;
                    if (selected == null or context.priority > self.contexts[selected.?].priority) selected = i;
                }
                const ctx = selected orelse break;
                visited_dev[ctx] = true;
                for (self.bindings[0..self.binding_count]) |binding| {
                    if (binding.context != ctx) continue;
                    const idx = binding.control.index();
                    if (blocked_dev[idx]) continue;
                    if (@abs(values[idx]) > binding.dead_zone and values[idx] != self.previous.values[idx]) {
                        const device: Device = switch (binding.control) {
                            .gamepad_axis => |v| .{ .gamepad = v.slot },
                            .gamepad_button => |v| .{ .gamepad = v.slot },
                            else => .keyboard_mouse,
                        };
                        if (!std.meta.eql(device, self.active_device)) {
                            self.active_device = device;
                            self.device_changed = true;
                        }
                    }
                    if (self.contexts[ctx].policy == .consume_controls) blocked_dev[idx] = true;
                }
                if (self.contexts[ctx].policy == .exclusive) break;
            }
            if (self.active_device == .gamepad and !snapshot.connected[self.active_device.gamepad]) {
                self.active_device = .keyboard_mouse;
                self.device_changed = true;
            } else if (self.active_device == .gamepad and snapshot.instances[self.active_device.gamepad] != self.previous.instances[self.active_device.gamepad]) {
                self.device_changed = true;
            }
            self.previous = snapshot.*;
        }

        fn evaluate(self: *Self, values: *const [control_count]f32) !void {
            var sums: [count][2]f32 = @splat(.{ 0, 0 });
            var blocked: [control_count]bool = @splat(false);
            var visited: [max_contexts]bool = @splat(false);
            for (0..self.context_count) |_| {
                var selected: ?usize = null;
                for (self.contexts[0..self.context_count], 0..) |context, i| {
                    if (!context.active or visited[i]) continue;
                    if (selected == null or context.priority > self.contexts[selected.?].priority) selected = i;
                }
                const ctx = selected orelse break;
                visited[ctx] = true;
                var reserved = blocked;
                const policy = self.contexts[ctx].policy;
                for (self.bindings[0..self.binding_count]) |binding| {
                    if (binding.context != ctx) continue;
                    const idx = binding.control.index();
                    if (policy != .pass_through) {
                        reserved[idx] = true;
                        if (binding.chord) |chord| reserved[chord.index()] = true;
                    }
                    if (self.suppressed[ctx][idx]) {
                        if (@abs(values[idx]) <= binding.dead_zone) {
                            self.suppressed[ctx][idx] = false;
                        } else {
                            continue;
                        }
                    }
                    if (blocked[idx]) continue;
                    if (binding.chord) |chord| {
                        const cidx = chord.index();
                        if (self.suppressed[ctx][cidx]) {
                            if (values[cidx] == 0) {
                                self.suppressed[ctx][cidx] = false;
                            } else {
                                continue;
                            }
                        }
                        if (blocked[cidx] or values[cidx] == 0) continue;
                    }
                    var v = values[idx];
                    if (@abs(v) <= binding.dead_zone) v = 0;
                    v *= binding.scale * @as(f32, if (binding.invert) -1 else 1);
                    const action_idx = @backingInt(binding.action);
                    if (self.specs[action_idx].kind == .button) {
                        if (v != 0) sums[action_idx][0] = 1;
                    } else {
                        sums[action_idx][if (binding.component == .x) 0 else 1] += v;
                    }
                }
                blocked = reserved;
                if (policy == .exclusive) break;
            }
            for (self.specs, 0..) |spec, i| {
                var xy = sums[i];
                if (spec.kind == .vector2 and spec.radial_dead_zone > 0) {
                    const len = @sqrt(xy[0] * xy[0] + xy[1] * xy[1]);
                    if (len <= spec.radial_dead_zone) {
                        xy = .{ 0, 0 };
                    } else {
                        const rescaled = (len - spec.radial_dead_zone) / (1.0 - spec.radial_dead_zone);
                        const scale_factor = rescaled / len;
                        xy[0] *= scale_factor;
                        xy[1] *= scale_factor;
                    }
                }
                if (spec.normalize) {
                    const len = @sqrt(xy[0] * xy[0] + xy[1] * xy[1]);
                    if (len > 1) {
                        xy[0] /= len;
                        xy[1] /= len;
                    }
                }
                const value: Value = switch (spec.kind) {
                    .button => .{ .button = xy[0] != 0 },
                    .scalar => .{ .scalar = xy[0] },
                    .vector2 => .{ .vector2 = xy },
                };
                const was = active(self.states[i].value);
                const now = active(value);
                self.states[i].value = value;
                if (now != was) {
                    self.durations[i] = 0;
                    self.repeat_at[i] = spec.held_delay + spec.repeat_interval;
                    try self.emit(i, if (now) .pressed else .released);
                }
            }
        }
    };
}

fn neutral(kind: Kind) Value {
    return switch (kind) {
        .button => .{ .button = false },
        .scalar => .{ .scalar = 0 },
        .vector2 => .{ .vector2 = .{ 0, 0 } },
    };
}
fn active(value: Value) bool {
    return switch (value) {
        .button => |v| v,
        .scalar => |v| v != 0,
        .vector2 => |v| v[0] != 0 or v[1] != 0,
    };
}

fn overlapsControl(a: Control, b: Control) bool {
    return a.index() == b.index();
}

fn controlSlot(control: Control) ?usize {
    return switch (control) {
        .gamepad_button => |v| v.slot,
        .gamepad_axis => |v| v.slot,
        else => null,
    };
}
