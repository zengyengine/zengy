//! Optional Window & Input Package (`official.window`).
//!
//! Provides `WindowService` (`engine.window/1`) and `InputService` (`engine.input/1`)
//! as an optional `engine.Module` without any dependencies inside `src/core/`.
//!
//! Features:
//! - Generational `WindowHandle` lifecycle (create, resize, requestClose, destroy).
//! - Per-frame input state tracking (mouse position, button clicks, keyboard presses, text).
//! - Emits `window.resized` and `window.close_requested` events via `EventBus`.

const std = @import("std");
const engine = @import("engine");

/// Frame pacing decision used by window providers that own the application loop.
pub const frame_pacing = @import("frame_pacing.zig");

pub const MODULE_OWNER_ID: u64 = 2001;

pub const WindowHandle = packed struct(u64) {
    index: u32,
    generation: u32,
};

pub const WindowDescriptor = struct {
    title: []const u8 = "Zengy Window",
    width: u32 = 1280,
    height: u32 = 720,
    dpi_scale: f32 = 1.0,
};

pub const WindowSize = struct {
    width: u32,
    height: u32,
    dpi_scale: f32,
};

const WindowSlot = struct {
    title: []const u8,
    width: u32,
    height: u32,
    dpi_scale: f32,
    generation: u32,
    alive: bool,
    close_requested: bool,
};

/// Mouse button identifiers tracked by `InputService`.
pub const MouseButton = enum(u8) {
    left = 0,
    right = 1,
    middle = 2,
};

/// System cursor shapes requested by UI widgets and applied by the active window backend.
pub const CursorShape = enum {
    default,
    pointer,
    text,
    ew_resize,
    ns_resize,
    grab,
    crosshair,
    nwse_resize,
};

/// Window-relative geometry used to place the platform IME candidate window.
/// Coordinates use SDL window units; `cursor_x` is the caret's horizontal offset
/// from `x`, also in window units.
pub const TextInputArea = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    cursor_x: i32 = 0,
};

/// Keyboard modifier flags active during the current frame.
pub const KeyModifiers = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    _pad: u4 = 0,

    /// Whether these modifiers mean a `Ctrl` shortcut. `AltGr` reports as `Ctrl+Alt` on Windows
    /// and types characters, so it is not one.
    pub fn isShortcut(self: KeyModifiers) bool {
        return self.ctrl and !self.alt;
    }
};

/// Standard SDL-aligned physical scancode constants for cross-package UI navigation.
pub const KeyCode = struct {
    pub const a: u8 = 4;
    pub const c: u8 = 6;
    pub const v: u8 = 25;
    pub const x: u8 = 27;
    pub const y: u8 = 28;
    pub const z: u8 = 29;
    pub const enter: u8 = 40;
    pub const escape: u8 = 41;
    pub const f10: u8 = 67;
    /// The "context menu" key next to the right control key.
    pub const menu: u8 = 101;
    pub const backspace: u8 = 42;
    pub const tab: u8 = 43;
    pub const space: u8 = 44;
    pub const right: u8 = 79;
    pub const left: u8 = 80;
    pub const down: u8 = 81;
    pub const up: u8 = 82;
    pub const home: u8 = 74;
    pub const end: u8 = 77;
    pub const delete: u8 = 76;
};

/// One digital input transition in the order it was received during a frame.
pub const InputTransition = struct {
    control: union(enum) {
        key: u8,
        mouse: MouseButton,
    },
    down: bool,
};

/// Per-frame input state service (`engine.input/1`).
pub const InputService = struct {
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    mouse_delta_x: f32 = 0,
    mouse_delta_y: f32 = 0,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    mouse_down: [3]bool = .{ false, false, false },
    mouse_clicked: [3]bool = .{ false, false, false },
    mouse_released: [3]bool = .{ false, false, false },
    keys_down: [256]bool = @splat(false),
    keys_pressed: [256]bool = @splat(false),
    modifiers: KeyModifiers = .{},
    last_text: [64]u8 = @splat(0),
    last_text_len: usize = 0,
    requested_cursor: CursorShape = .default,
    // Append new service fields to preserve offsets used by existing capability consumers.
    keys_released: [256]bool = @splat(false),
    transitions: [520]InputTransition = undefined,
    transition_count: usize = 0,
    /// UTF-8 preedit text for the current IME composition; this is not committed input.
    text_editing: [64]u8 = @splat(0),
    text_editing_len: usize = 0,
    /// SDL-compatible composition cursor start and selection length; -1 means unspecified.
    text_editing_start: i32 = -1,
    text_editing_selection_len: i32 = -1,
    /// Current focused text editor geometry for platform IME placement, if known.
    text_input_area: ?TextInputArea = null,
    /// True when an IME editing event was received this frame, including an
    /// empty event that ends composition. False means no preedit update;
    /// retained editors must not interpret frame reset alone as cancellation.
    text_editing_updated: bool = false,
    /// Held keys for which the platform sent its keyboard auto-repeat this frame.
    keys_repeated: [256]bool = @splat(false),

    pub fn beginFrame(self: *InputService) void {
        self.mouse_clicked = .{ false, false, false };
        self.mouse_released = .{ false, false, false };
        self.mouse_delta_x = 0;
        self.mouse_delta_y = 0;
        self.scroll_x = 0;
        self.scroll_y = 0;
        @memset(&self.keys_pressed, false);
        @memset(&self.keys_released, false);
        @memset(&self.keys_repeated, false);
        self.transition_count = 0;
        self.last_text_len = 0;
        self.text_editing_len = 0;
        self.text_editing_start = -1;
        self.text_editing_selection_len = -1;
        self.text_editing_updated = false;
        self.requested_cursor = .default;
    }

    pub fn injectMouseMove(self: *InputService, x: f32, y: f32) void {
        self.mouse_delta_x += x - self.mouse_x;
        self.mouse_delta_y += y - self.mouse_y;
        self.mouse_x = x;
        self.mouse_y = y;
    }

    pub fn injectMouseWheel(self: *InputService, dx: f32, dy: f32) void {
        self.scroll_x += dx;
        self.scroll_y += dy;
    }

    pub fn injectMouseButton(self: *InputService, button: MouseButton, down: bool) void {
        const idx = @backingInt(button);
        if (down and !self.mouse_down[idx]) {
            self.mouse_clicked[idx] = true;
            self.appendTransition(.{ .mouse = button }, true);
        } else if (!down and self.mouse_down[idx]) {
            self.mouse_released[idx] = true;
            self.appendTransition(.{ .mouse = button }, false);
        }
        self.mouse_down[idx] = down;
    }

    pub fn injectKey(self: *InputService, key_code: u8, down: bool) void {
        if (down and !self.keys_down[key_code]) {
            self.keys_pressed[key_code] = true;
            self.appendTransition(.{ .key = key_code }, true);
        } else if (!down and self.keys_down[key_code]) {
            self.keys_released[key_code] = true;
            self.appendTransition(.{ .key = key_code }, false);
        }
        self.keys_down[key_code] = down;
    }

    /// Records one platform auto-repeat of a held key. It is neither a press edge nor a transition, and it is ignored
    /// for a key that is up, for example one released by `releaseAll` when the window lost focus.
    pub fn injectKeyRepeat(self: *InputService, key_code: u8) void {
        if (self.keys_down[key_code]) self.keys_repeated[key_code] = true;
    }

    /// Releases all held keyboard and mouse controls, for example when the window loses focus.
    pub fn releaseAll(self: *InputService) void {
        for (&self.keys_down, 0..) |is_down, index| {
            if (is_down) self.injectKey(@intCast(index), false);
        }
        for (std.enums.values(MouseButton)) |button| {
            if (self.isMouseDown(button)) self.injectMouseButton(button, false);
        }
        self.modifiers = .{};
    }

    fn appendTransition(self: *InputService, control: @FieldType(InputTransition, "control"), down: bool) void {
        if (self.transition_count >= self.transitions.len) return;
        self.transitions[self.transition_count] = .{ .control = control, .down = down };
        self.transition_count += 1;
    }

    /// Returns digital transitions in their original frame order.
    pub fn inputTransitions(self: *const InputService) []const InputTransition {
        return self.transitions[0..self.transition_count];
    }

    pub fn injectModifiers(self: *InputService, mods: KeyModifiers) void {
        self.modifiers = mods;
    }

    /// Appends committed UTF-8 text, retaining only complete code points when
    /// the per-frame buffer fills. Separate events are not split byte streams.
    pub fn injectText(self: *InputService, text: []const u8) void {
        // Append: several text events can arrive in one frame (fast typing, IME commits).
        const room = self.last_text.len - self.last_text_len;
        var copy_len = @min(text.len, room);
        if (copy_len < text.len) {
            // A continuation byte at the first omitted position means the
            // prefix ends inside a code point; omit its leading byte too.
            while (copy_len > 0 and (text[copy_len] & 0xc0) == 0x80) : (copy_len -= 1) {}
        }
        @memcpy(self.last_text[self.last_text_len..][0..copy_len], text[0..copy_len]);
        self.last_text_len += copy_len;
    }

    /// Replaces the current UTF-8 IME preedit state without committing it to `last_text`.
    /// Text is truncated only at a code point boundary; `start` and `selection_len` are preserved as supplied.
    pub fn injectTextEditing(self: *InputService, text: []const u8, start: i32, selection_len: i32) void {
        self.text_editing_updated = true;
        var copy_len = @min(text.len, self.text_editing.len);
        if (copy_len > 0 and copy_len < text.len) {
            var start_byte = copy_len - 1;
            while (start_byte > 0 and (text[start_byte] & 0xc0) == 0x80) : (start_byte -= 1) {}
            const seq_len = std.unicode.utf8ByteSequenceLength(text[start_byte]) catch 1;
            if (start_byte + seq_len > copy_len) copy_len = start_byte;
        }
        @memcpy(self.text_editing[0..copy_len], text[0..copy_len]);
        self.text_editing_len = copy_len;
        self.text_editing_start = start;
        self.text_editing_selection_len = selection_len;
    }

    /// Sets or clears the window-relative area used to position native IME UI.
    pub fn setTextInputArea(self: *InputService, area: ?TextInputArea) void {
        self.text_input_area = area;
    }

    pub fn isMouseDown(self: *const InputService, button: MouseButton) bool {
        return self.mouse_down[@backingInt(button)];
    }

    pub fn wasMouseClicked(self: *const InputService, button: MouseButton) bool {
        return self.mouse_clicked[@backingInt(button)];
    }

    pub fn wasMouseReleased(self: *const InputService, button: MouseButton) bool {
        return self.mouse_released[@backingInt(button)];
    }

    pub fn isKeyDown(self: *const InputService, key_code: u8) bool {
        return self.keys_down[key_code];
    }

    /// Returns whether `key_code` went down during the current frame. Auto-repeat of a held key does not count.
    pub fn wasKeyPressed(self: *const InputService, key_code: u8) bool {
        return self.keys_pressed[key_code];
    }

    /// Returns whether `key_code` went down or auto-repeated during the current frame, with the delay and rate of the
    /// user's system settings. Meant for editing text and for moving through lists; use `wasKeyPressed` for actions.
    pub fn wasKeyPressedOrRepeated(self: *const InputService, key_code: u8) bool {
        return self.keys_pressed[key_code] or self.keys_repeated[key_code];
    }

    /// Returns whether `key_code` was released during the current frame.
    pub fn wasKeyReleased(self: *const InputService, key_code: u8) bool {
        return self.keys_released[key_code];
    }

    pub fn setRequestedCursor(self: *InputService, shape: CursorShape) void {
        self.requested_cursor = shape;
    }
};

/// Optional clipboard backend vtable installed by native window providers (e.g. SDL3).
pub const ClipboardVTable = struct {
    get_text: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator) ?[]u8 = null,
    set_text: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    ctx: ?*anyopaque = null,
};

pub const WindowService = struct {
    allocator: std.mem.Allocator,
    windows: std.ArrayList(WindowSlot),
    events: *engine.EventBus,
    clipboard_buf: std.ArrayList(u8) = .empty,
    clipboard_vtable: ClipboardVTable = .{},

    pub fn init(allocator: std.mem.Allocator, events: *engine.EventBus) WindowService {
        return .{
            .allocator = allocator,
            .windows = .empty,
            .events = events,
        };
    }

    pub fn deinit(self: *WindowService) void {
        for (self.windows.items) |w| {
            if (w.title.len > 0) self.allocator.free(w.title);
        }
        self.windows.deinit(self.allocator);
        self.clipboard_buf.deinit(self.allocator);
    }

    /// Installs a platform clipboard backend (used by SDL3 window provider).
    pub fn setClipboardVTable(self: *WindowService, vtable: ClipboardVTable) void {
        self.clipboard_vtable = vtable;
    }

    /// Writes `text` to the active clipboard (OS clipboard if available, otherwise headless buffer).
    pub fn setClipboardText(self: *WindowService, text: []const u8) !void {
        if (self.clipboard_vtable.set_text) |set_fn| {
            set_fn(self.clipboard_vtable.ctx, text);
            return;
        }
        self.clipboard_buf.clearRetainingCapacity();
        try self.clipboard_buf.appendSlice(self.allocator, text);
    }

    /// Reads the current clipboard contents; caller owns the returned slice.
    pub fn getClipboardText(self: *const WindowService, allocator: std.mem.Allocator) ![]u8 {
        if (self.clipboard_vtable.get_text) |get_fn| {
            if (get_fn(self.clipboard_vtable.ctx, allocator)) |owned| {
                return owned;
            }
            return try allocator.alloc(u8, 0);
        }
        return try allocator.dupe(u8, self.clipboard_buf.items);
    }

    pub fn createWindow(self: *WindowService, desc: WindowDescriptor) !WindowHandle {
        const title_copy = try self.allocator.dupe(u8, desc.title);
        errdefer self.allocator.free(title_copy);

        for (self.windows.items, 0..) |*slot, i| {
            if (!slot.alive) {
                const gen = if (slot.generation == 0) @as(u32, 1) else slot.generation;
                slot.* = .{
                    .title = title_copy,
                    .width = desc.width,
                    .height = desc.height,
                    .dpi_scale = desc.dpi_scale,
                    .generation = gen,
                    .alive = true,
                    .close_requested = false,
                };
                return .{ .index = @intCast(i), .generation = gen };
            }
        }

        const idx: u32 = @intCast(self.windows.items.len);
        try self.windows.append(self.allocator, .{
            .title = title_copy,
            .width = desc.width,
            .height = desc.height,
            .dpi_scale = desc.dpi_scale,
            .generation = 1,
            .alive = true,
            .close_requested = false,
        });
        return .{ .index = idx, .generation = 1 };
    }

    fn getSlotMut(self: *WindowService, handle: WindowHandle) ?*WindowSlot {
        if (handle.index >= self.windows.items.len) return null;
        const slot = &self.windows.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot;
    }

    fn getSlotConst(self: *const WindowService, handle: WindowHandle) ?*const WindowSlot {
        if (handle.index >= self.windows.items.len) return null;
        const slot = &self.windows.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot;
    }

    pub fn getSize(self: *const WindowService, handle: WindowHandle) ?WindowSize {
        const slot = self.getSlotConst(handle) orelse return null;
        return .{
            .width = slot.width,
            .height = slot.height,
            .dpi_scale = slot.dpi_scale,
        };
    }

    pub fn resize(self: *WindowService, handle: WindowHandle, width: u32, height: u32) bool {
        const slot = self.getSlotMut(handle) orelse return false;
        slot.width = width;
        slot.height = height;
        self.events.post(.{
            .name = "window.resized",
            .payload = "resized",
            .entity_handle = @bitCast(handle),
        }) catch {};
        return true;
    }

    pub fn requestClose(self: *WindowService, handle: WindowHandle) bool {
        const slot = self.getSlotMut(handle) orelse return false;
        slot.close_requested = true;
        self.events.post(.{
            .name = "window.close_requested",
            .payload = "close",
            .entity_handle = @bitCast(handle),
        }) catch {};
        return true;
    }

    pub fn shouldClose(self: *const WindowService, handle: WindowHandle) bool {
        const slot = self.getSlotConst(handle) orelse return true;
        return slot.close_requested;
    }

    pub fn destroyWindow(self: *WindowService, handle: WindowHandle) bool {
        const slot = self.getSlotMut(handle) orelse return false;
        if (slot.title.len > 0) {
            self.allocator.free(slot.title);
            slot.title = &.{};
        }
        slot.alive = false;
        slot.generation +%= 1;
        return true;
    }
};

const WindowModuleState = struct {
    window_svc: WindowService,
    input_svc: InputService,
};

/// Typed handle published by a platform provider that owns its input service separately.
pub const InputServiceResource = struct {
    /// Provider-owned input service. The provider outlives consumers through module shutdown order.
    service: *InputService,
};

/// Returns the engine-owned input service when the window domain is initialized.
pub fn inputService(app: *engine.App) ?*InputService {
    if (app.resources.get(WindowModuleState)) |state| return &state.input_svc;
    const resource = app.resources.get(InputServiceResource) orelse return null;
    return resource.service;
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));

    try app.resources.insert(WindowModuleState, .{
        .window_svc = WindowService.init(app.allocator, &app.events),
        .input_svc = .{},
    });

    const state = app.resources.get(WindowModuleState).?;

    try app.services.register(.{
        .capability = "engine.window",
        .major_version = 1,
        .provider_id = "official.window.headless",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = &state.window_svc,
        .api_size = @sizeOf(WindowService),
    });

    try app.services.register(.{
        .capability = "engine.input",
        .major_version = 1,
        .provider_id = "official.input.default",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = &state.input_svc,
        .api_size = @sizeOf(InputService),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    if (app.resources.get(WindowModuleState)) |state| {
        state.window_svc.deinit();
        _ = app.resources.remove(WindowModuleState);
    }
}

pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.window",
            .version = "0.2.0",
            .provides_capabilities = &.{ "engine.window/1", "engine.input/1" },
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
