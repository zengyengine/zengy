//! Headless UI Widget Behaviors (`official.ui.widgets`).
//!
//! Implements backend-neutral, styling-free widget state machines and input
//! routing on top of `ui_core.UiTree` and `window.InputService`.
//! Provides `engine.ui.widgets/1` service and `WidgetEventQueue`.

const std = @import("std");
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");

pub const color = @import("color.zig");
pub const events = @import("events.zig");
pub const text_edit = @import("text_edit.zig");

pub const MODULE_OWNER_ID: u64 = 2025;

/// Discriminated headless widget behavior attached to a `UiNodeId`.
pub const BehaviorKind = union(enum) {
    button: struct {
        activate_on_press: bool = false,
    },
    checkbox: struct {
        checked: bool = false,
        fast_click: bool = false,
        auto_update: bool = true,
    },
    radio: struct {
        group_id: u32,
        checked: bool = false,
        fast_click: bool = false,
        auto_update: bool = true,
    },
    disclosure: struct {
        expanded: bool = false,
        target_body: ?ui_core.UiNodeId = null,
        auto_update: bool = true,
        /// Row where a `Shift` range starts in a tree view.
        range_anchor: bool = false,
    },
    slider: struct {
        value: f64 = 0,
        range: events.NumericRange = .{ .min = 0, .max = 1 },
        step: f64 = 0,
        orientation: events.ControlOrientation = .horizontal,
        track_click: events.TrackClick = .drag,
        thumb_node: ?ui_core.UiNodeId = null,
        auto_update: bool = true,
        dragging: bool = false,
        /// Value when the current pointer drag began, recorded for undo.
        drag_start: f64 = 0,
    },
    number_input: struct {
        value: events.NumericValue = .{ .f32 = 0 },
        range: events.NumericRange = .{},
        step: f64 = 0.1,
        precision: u8 = 3,
        /// Range for dragging and stepping. Typed values may leave it, up to `range`.
        soft_range: ?events.NumericRange = null,
        snap_to_step: bool = false,
        wrap: bool = false,
        units: events.NumericUnits = .{},
        /// Hash of the text when editing started; unchanged text keeps the exact value.
        edit_start: u64 = 0,
        mode: enum { idle, dragging, editing } = .idle,
        drag_accum_px: f32 = 0,
        drag_start_val: f64 = 0,
        drag_val: f64 = 0,
        edit: text_edit.TextEditState = .{},
        auto_update: bool = true,
    },
    text_input: struct {
        max_len: usize = 256,
        hex_only: bool = false,
        numeric_only: bool = false,
        multiline: bool = false,
        edit: text_edit.TextEditState = .{},
    },
    scrollbar: struct {
        target_scroll: ui_core.UiNodeId,
        thumb_node: ?ui_core.UiNodeId = null,
        orientation: events.ControlOrientation = .vertical,
        dragging: bool = false,
        drag_offset: f32 = 0,
    },
    listbox: struct {
        selected_index: ?usize = null,
        auto_update: bool = true,
        /// `Ctrl` toggles rows and `Shift` selects a range; `selected_index` is the last row used.
        multiple: bool = false,
        /// Row where a `Shift` range starts.
        anchor: ?usize = null,
    },
    list_item: struct {
        listbox_node: ui_core.UiNodeId,
        index: usize,
    },
    popover: struct {
        anchor: ui_core.UiNodeId,
        anchor_point: ?[2]f32 = null,
        context_target: ?ui_core.UiNodeId = null,
        placement: events.PopoverPlacement = .{},
        open: bool = false,
        was_open: bool = false,
        restore_focus: ?ui_core.UiNodeId = null,
        dismiss_on_outside: bool = true,
        match_anchor_width: bool = false,
        window_margin: f32 = 6.0,
        /// Builds the children each time the popup opens. They are destroyed after it closes.
        content: ?PopupContent = null,
        content_state: enum { empty, built, closed } = .empty,
    },
    menu_trigger: struct {
        popup_node: ui_core.UiNodeId,
        menubar_group: u32 = 0,
        /// Last option chosen from a select-style popup.
        selected_index: ?usize = null,
        /// Parent popup when this trigger opens a submenu.
        submenu_of: ?ui_core.UiNodeId = null,
    },
    menu_item: struct {
        popup_node: ui_core.UiNodeId,
        select_trigger: ?ui_core.UiNodeId = null,
        /// Position of this option; reported when `select_trigger` is set.
        index: usize = 0,
        /// Checkable items toggle `UiNode.checked`; radio items share a non-zero group.
        check: enum { none, checkbox, radio } = .none,
        radio_group: u32 = 0,
    },
    tooltip: struct {
        target_node: ui_core.UiNodeId,
        delay_ms: f32 = 350.0,
        hover_ms: f32 = 0.0,
        /// Set by `Escape`; cleared when hover and focus leave the target.
        dismissed: bool = false,
        open: bool = false,
    },
    range_slider: struct {
        min_val: f64 = 0.2,
        max_val: f64 = 0.8,
        range: events.NumericRange = .{ .min = 0, .max = 1 },
        step: f64 = 0,
        min_thumb: ?ui_core.UiNodeId = null,
        max_thumb: ?ui_core.UiNodeId = null,
        fill_node: ?ui_core.UiNodeId = null,
        active_thumb: enum { none, min, max } = .none,
        auto_update: bool = true,
    },
    keybind_input: struct {
        listening: bool = false,
        key: ?u8 = null,
        mods: window.KeyModifiers = .{},
        label_buf: [48]u8 = @splat(0),
        label_len: usize = 0,
    },
    color_plane: struct {
        x_val: f32 = 0.5,
        y_val: f32 = 0.5,
        thumb_node: ?ui_core.UiNodeId = null,
        dragging: bool = false,
    },
    color_wheel: struct {
        hue_deg: f32 = 0,
        whiteness: f32 = 0,
        blackness: f32 = 0,
        ring_width: f32 = 12.0,
        ring_thumb: ?ui_core.UiNodeId = null,
        tri_thumb: ?ui_core.UiNodeId = null,
        drag_part: enum { none, ring, triangle } = .none,
    },
    number_stepper: struct {
        target_input: ui_core.UiNodeId,
        dir: i8,
    },
    tabs: struct {
        active_tab: usize = 0,
        auto_update: bool = true,
        /// Container shared by the tabs of one strip; activating a tab deselects the others.
        list: ?ui_core.UiNodeId = null,
        /// Emits `.activate` for every press on the tab, besides the selection event.
        activate_on_press: bool = true,
        /// Content shown while this tab is selected.
        panel: ?ui_core.UiNodeId = null,
        /// The strip runs top to bottom: the up and down arrows move the selection.
        vertical: bool = false,
    },
    /// Divider that resizes the panes on both sides when dragged or moved with the arrows.
    split_handle: struct {
        before: ui_core.UiNodeId,
        after: ui_core.UiNodeId,
        /// Panes are stacked top to bottom instead of side by side.
        stacked: bool = false,
        min_px: f32 = 64,
        grab: f32 = 0,
    },
    /// Corner grip that resizes `target` (a floating panel or dialog) by dragging or with arrows.
    resize_handle: struct {
        target: ui_core.UiNodeId,
        min: [2]f32 = .{ 160, 80 },
        grab: [2]f32 = .{ 0, 0 },
    },
    /// Title bar that moves `target` (a floating panel or dialog) by dragging.
    move_handle: struct {
        target: ui_core.UiNodeId,
        grab: [2]f32 = .{ 0, 0 },
    },
};

/// Bound headless widget record stored in `WidgetManager`.
pub const WidgetBinding = struct {
    node: ui_core.UiNodeId,
    tag: []const u8,
    behavior: BehaviorKind,
};

/// Frame data handed to synchronization hooks registered with `WidgetManager.addSync`.
pub const PopupContent = struct {
    /// Passed to `build`. It must stay valid while the popup exists.
    context: *anyopaque,
    /// Adds the children of `popup`. After an error the popup is emptied and the error ends the frame.
    build: *const fn (context: *anyopaque, tree: *ui_core.UiTree, mgr: *WidgetManager, popup: ui_core.UiNodeId) anyerror!void,
};

pub const SyncContext = struct {
    tree: *ui_core.UiTree,
    manager: *WidgetManager,
    /// Input of the current frame.
    input: *const window.InputService,
    /// Frame delta in milliseconds.
    dt_ms: f32,
};

const SyncHook = struct {
    /// `null` for frame hooks, which live as long as the manager.
    node: ?ui_core.UiNodeId,
    type_key: *const anyopaque,
    state: *anyopaque,
    run: *const fn (state: *anyopaque, ctx: *const SyncContext, node: ?ui_core.UiNodeId) void,
    destroy: *const fn (state: *anyopaque, allocator: std.mem.Allocator) void,
};

/// Central headless widget runtime managing interactions, popovers, and events.
pub const WidgetManager = struct {
    allocator: std.mem.Allocator,
    bindings: std.ArrayList(WidgetBinding) = .empty,
    /// Node id -> index into `bindings` so `attach`/`findByNode` are O(1) instead of O(n).
    node_index: std.AutoHashMapUnmanaged(ui_core.UiNodeId, u32) = .empty,
    event_queue: events.WidgetEventQueue,
    undo_history: text_edit.UndoHistory = .{},
    last_edit_consumed_undo: bool = false,
    focused_input_handled_frame: bool = false,
    pending_pointer_down_node: ?ui_core.UiNodeId = null,
    suppressed_pointer_down_node: ?ui_core.UiNodeId = null,
    /// Frame hooks run first, then node hooks, each in registration order.
    hooks: std.ArrayList(SyncHook) = .empty,
    /// Open modals and the node focused before each one, restored when it closes.
    modal_stack: [8]ModalFocus = undefined,
    modal_depth: usize = 0,
    last_focus: ?ui_core.UiNodeId = null,
    /// Time accumulated from frame deltas, used to recognise double clicks.
    clock_ms: f64 = 0,
    last_press: struct { node: ?ui_core.UiNodeId = null, x: f32 = 0, y: f32 = 0, ms: f64 = 0, count: u8 = 0 } = .{},
    hook_index: std.AutoHashMapUnmanaged(HookKey, u32) = .empty,

    const ModalFocus = struct { modal: ui_core.UiNodeId, prior: ?ui_core.UiNodeId };
    const HookKey = struct { node: ?ui_core.UiNodeId, type_key: usize };

    /// Keeps `value` and calls `run` at the end of every widget frame while `node` is alive.
    /// This is how styling libraries and third-party widgets stay synchronized without the
    /// application calling them. Registering the same type on the same node replaces the value.
    /// A `null` node registers a frame hook that runs before all node hooks. `run` may register
    /// further hooks but must not call `removeSync`.
    pub fn addSync(
        self: *WidgetManager,
        comptime T: type,
        node: ?ui_core.UiNodeId,
        value: T,
        comptime run: fn (state: *T, ctx: *const SyncContext, node: ?ui_core.UiNodeId) void,
    ) !void {
        const Wrapper = struct {
            fn call(raw: *anyopaque, ctx: *const SyncContext, id: ?ui_core.UiNodeId) void {
                run(@ptrCast(@alignCast(raw)), ctx, id);
            }
            fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
                allocator.destroy(@as(*T, @ptrCast(@alignCast(raw))));
            }
        };
        const hook_key = HookKey{ .node = node, .type_key = @intFromPtr(syncTypeKey(T)) };
        if (self.hook_index.get(hook_key)) |i| {
            @as(*T, @ptrCast(@alignCast(self.hooks.items[i].state))).* = value;
            return;
        }
        try self.hook_index.ensureUnusedCapacity(self.allocator, 1);
        try self.hooks.ensureUnusedCapacity(self.allocator, 1);
        const state = try self.allocator.create(T);
        state.* = value;
        self.hook_index.putAssumeCapacity(hook_key, @intCast(self.hooks.items.len));
        self.hooks.appendAssumeCapacity(.{
            .node = node,
            .type_key = syncTypeKey(T),
            .state = state,
            .run = Wrapper.call,
            .destroy = Wrapper.destroy,
        });
    }

    /// Returns the state registered with `addSync` for `node`, for a module to update it.
    pub fn syncState(self: *WidgetManager, comptime T: type, node: ?ui_core.UiNodeId) ?*T {
        const i = self.hook_index.get(.{ .node = node, .type_key = @intFromPtr(syncTypeKey(T)) }) orelse return null;
        return @ptrCast(@alignCast(self.hooks.items[i].state));
    }

    /// Removes every hook registered with state type `T`. A module calls this before the
    /// data its hooks borrow goes away.
    pub fn removeSync(self: *WidgetManager, comptime T: type) void {
        const key = syncTypeKey(T);
        var kept: usize = 0;
        for (self.hooks.items) |hook| {
            if (hook.type_key == key) {
                hook.destroy(hook.state, self.allocator);
                continue;
            }
            self.hooks.items[kept] = hook;
            kept += 1;
        }
        self.reindexHooks(kept);
    }

    fn syncTypeKey(comptime T: type) *const anyopaque {
        const Key = struct {
            const Type = T;
            var byte: u8 = 0;
        };
        return &Key.byte;
    }

    fn reindexHooks(self: *WidgetManager, kept: usize) void {
        if (kept == self.hooks.items.len) return;
        self.hooks.shrinkRetainingCapacity(kept);
        self.hook_index.clearRetainingCapacity();
        for (self.hooks.items, 0..) |hook, i| {
            // Capacity is retained and the map only shrank.
            self.hook_index.putAssumeCapacity(.{ .node = hook.node, .type_key = @intFromPtr(hook.type_key) }, @intCast(i));
        }
    }

    fn runSyncHooks(self: *WidgetManager, tree: *ui_core.UiTree, input: *const window.InputService, dt_ms: f32) void {
        const ctx = SyncContext{ .tree = tree, .manager = self, .input = input, .dt_ms = dt_ms };
        // Indices, not slices: a hook may build widgets and so register further hooks, which
        // first run on the next frame.
        const count = self.hooks.items.len;
        for (0..count) |i| {
            const hook = self.hooks.items[i];
            if (hook.node == null) hook.run(hook.state, &ctx, null);
        }
        for (0..count) |i| {
            const hook = self.hooks.items[i];
            const node = hook.node orelse continue;
            if (tree.resolveId(node) != null) hook.run(hook.state, &ctx, node);
        }
    }

    fn pruneDeadHooks(self: *WidgetManager, tree: *const ui_core.UiTree) void {
        var kept: usize = 0;
        for (self.hooks.items) |hook| {
            if (hook.node != null and tree.resolveId(hook.node.?) == null) {
                hook.destroy(hook.state, self.allocator);
                continue;
            }
            self.hooks.items[kept] = hook;
            kept += 1;
        }
        self.reindexHooks(kept);
    }

    fn clearHooks(self: *WidgetManager) void {
        for (self.hooks.items) |hook| hook.destroy(hook.state, self.allocator);
        self.hooks.clearRetainingCapacity();
        self.hook_index.clearRetainingCapacity();
    }

    /// Returns the first event emitted for `node` in the last frame.
    pub fn eventFor(self: *const WidgetManager, node: ui_core.UiNodeId) ?events.WidgetEvent {
        for (self.eventsSlice()) |ev| {
            if (std.meta.eql(ev.node, node)) return ev;
        }
        return null;
    }

    /// True when `node` was activated (clicked or triggered from the keyboard) in the last frame.
    pub fn activated(self: *const WidgetManager, node: ui_core.UiNodeId) bool {
        for (self.eventsSlice()) |ev| {
            if (ev.payload == .activate and std.meta.eql(ev.node, node)) return true;
        }
        return false;
    }

    /// Initializes `WidgetManager`.
    pub fn init(allocator: std.mem.Allocator) WidgetManager {
        return .{
            .allocator = allocator,
            .event_queue = events.WidgetEventQueue.init(allocator),
        };
    }

    /// Frees all bindings and event buffers.
    pub fn deinit(self: *WidgetManager) void {
        for (self.bindings.items) |b| {
            if (b.tag.len > 0) self.allocator.free(b.tag);
        }
        self.bindings.deinit(self.allocator);
        self.node_index.deinit(self.allocator);
        self.clearHooks();
        self.hooks.deinit(self.allocator);
        self.hook_index.deinit(self.allocator);
        self.event_queue.deinit();
    }

    /// Removes all registered widget bindings.
    pub fn clear(self: *WidgetManager) void {
        for (self.bindings.items) |b| {
            if (b.tag.len > 0) self.allocator.free(b.tag);
        }
        self.bindings.clearRetainingCapacity();
        self.node_index.clearRetainingCapacity();
        self.clearHooks();
        self.event_queue.clear();
        self.focused_input_handled_frame = false;
        self.pending_pointer_down_node = null;
        self.suppressed_pointer_down_node = null;
    }

    /// Registers a headless behavior on `node` with an optional string `tag`.
    pub fn attach(self: *WidgetManager, node: ui_core.UiNodeId, tag: []const u8, behavior: BehaviorKind) !usize {
        const tag_copy = if (tag.len > 0) try self.allocator.dupe(u8, tag) else &.{};
        errdefer if (tag_copy.len > 0) self.allocator.free(tag_copy);

        // Replace existing binding on the same node if present.
        if (self.node_index.get(node)) |i| {
            const b = &self.bindings.items[i];
            if (b.tag.len > 0) self.allocator.free(b.tag);
            b.* = .{ .node = node, .tag = tag_copy, .behavior = behavior };
            return i;
        }
        const idx = self.bindings.items.len;
        // Reserve the index entry first so a failed append cannot leave a dangling map entry.
        try self.node_index.ensureUnusedCapacity(self.allocator, 1);
        try self.bindings.append(self.allocator, .{
            .node = node,
            .tag = tag_copy,
            .behavior = behavior,
        });
        self.node_index.putAssumeCapacity(node, @intCast(idx));
        return idx;
    }

    /// Sets a slider from an assistive value written as decimal text.
    /// Errors: `InvalidNode`, `UnsupportedAction`, `InvalidValue`.
    pub fn applyAssistiveSlider(self: *WidgetManager, tree: *ui_core.UiTree, node: ui_core.UiNodeId, value: []const u8) !void {
        const binding = self.findByNode(node) orelse return error.InvalidNode;
        if (binding.behavior != .slider) return error.UnsupportedAction;
        const parsed = std.fmt.parseFloat(f64, value) catch return error.InvalidValue;
        const range = binding.behavior.slider.range;
        binding.behavior.slider.value = std.math.clamp(parsed, range.min, range.max);
        if (tree.resolveId(node)) |idx| tree.setFocus(idx, true);
        try self.event_queue.push(.{ .node = node, .tag = binding.tag, .is_final = true, .payload = .{ .value_f64 = binding.behavior.slider.value } });
    }

    /// Finds the mutable binding for `node`, if any.
    pub fn findByNode(self: *WidgetManager, node: ui_core.UiNodeId) ?*WidgetBinding {
        const i = self.node_index.get(node) orelse return null;
        return &self.bindings.items[i];
    }

    /// Finds the mutable binding by `tag`, if any.
    pub fn findByTag(self: *WidgetManager, tag: []const u8) ?*WidgetBinding {
        for (self.bindings.items) |*b| {
            if (std.mem.eql(u8, b.tag, tag)) return b;
        }
        return null;
    }

    /// Returns the slice of events emitted during the last `processFrame`.
    pub fn eventsSlice(self: *const WidgetManager) []const events.WidgetEvent {
        return self.event_queue.items.items;
    }

    /// Context passed from `processFrameWithRuntime` to `handleRoutedEvent`.
    pub const RuntimeDispatchCtx = struct {
        input: *window.InputService,
        win_svc: ?*window.WindowService = null,
    };

    /// Whether widgets act again on auto-repeat of `code`: moving, deleting and undo/redo.
    fn keyRepeats(code: u8, mods: window.KeyModifiers) bool {
        const Key = window.KeyCode;
        return switch (code) {
            Key.left, Key.right, Key.up, Key.down, Key.home, Key.end, Key.backspace, Key.delete => true,
            Key.z, Key.y => mods.isShortcut(),
            else => false,
        };
    }

    /// Converts a `window.InputService` state into a backend-neutral `UiInputSnapshot`.
    pub fn snapshotFromInput(input: *const window.InputService) ui_core.runtime.UiRuntime.UiInputSnapshot {
        var mods: u8 = 0;
        if (input.modifiers.shift) mods |= 1;
        if (input.modifiers.ctrl) mods |= 2;
        if (input.modifiers.alt) mods |= 4;
        var key_down_code: u16 = 0;
        var key_up_code: u16 = 0;
        for (input.inputTransitions()) |tr| {
            switch (tr.control) {
                .key => |code| {
                    if (tr.down) {
                        if (key_down_code == 0 and code != 0 and code != window.KeyCode.tab and code != window.KeyCode.escape) {
                            key_down_code = code;
                        }
                    } else {
                        if (key_up_code == 0 and code != 0) {
                            key_up_code = code;
                        }
                    }
                },
                .mouse => {},
            }
        }
        if (key_down_code == 0) {
            for (input.keys_pressed, 0..) |pressed, idx| {
                if (pressed and idx != 0 and idx != window.KeyCode.tab and idx != window.KeyCode.escape) {
                    key_down_code = @intCast(idx);
                    break;
                }
            }
        }
        // A repeat only fills a frame without a press, and never for activation keys, so a handler that acts on
        // `key_down` does not run again while its key is held.
        var key_repeat = false;
        if (key_down_code == 0) {
            for (input.keys_repeated, 0..) |repeated, idx| {
                if (repeated and keyRepeats(@intCast(idx), input.modifiers)) {
                    key_down_code = @intCast(idx);
                    key_repeat = true;
                    break;
                }
            }
        }
        if (key_up_code == 0) {
            for (input.keys_released, 0..) |released, idx| {
                if (released and idx != 0) {
                    key_up_code = @intCast(idx);
                    break;
                }
            }
        }
        return .{
            .mouse_x = input.mouse_x,
            .mouse_y = input.mouse_y,
            .left_down = input.isMouseDown(.left),
            .left_clicked = input.wasMouseClicked(.left),
            .left_released = input.wasMouseReleased(.left),
            .right_down = input.isMouseDown(.right),
            .right_clicked = input.wasMouseClicked(.right),
            .right_released = input.wasMouseReleased(.right),
            .middle_down = input.isMouseDown(.middle),
            .middle_clicked = input.wasMouseClicked(.middle),
            .middle_released = input.wasMouseReleased(.middle),
            .wheel_dy = input.scroll_y,
            .key_down_code = key_down_code,
            .key_repeat = key_repeat,
            .key_up_code = key_up_code,
            .tab_pressed = input.wasKeyPressed(window.KeyCode.tab),
            .escape_pressed = input.wasKeyPressed(window.KeyCode.escape),
            .shift = input.modifiers.shift,
            .ctrl = input.modifiers.ctrl,
            .alt = input.modifiers.alt,
            .modifiers = mods,
            .text = if (!input.modifiers.isShortcut() and input.last_text_len > 0) input.last_text[0..input.last_text_len] else "",
        };
    }

    /// Handles a routed `UiEvent` after `EventRouter` and `BehaviorHost`, respecting `ev.default_prevented`.
    pub fn handleRoutedEvent(
        self: *WidgetManager,
        tree: *ui_core.UiTree,
        target_idx: usize,
        ev: *ui_core.event_router.UiEvent,
        input: ?*window.InputService,
        win_svc: ?*window.WindowService,
    ) bool {
        if (ev.default_prevented) return false;
        const target_id = tree.idOf(target_idx) orelse return false;

        switch (ev.kind) {
            .pointer_down => {
                if (ev.button == 0) {
                    self.pending_pointer_down_node = null;
                    self.suppressed_pointer_down_node = null;
                    self.handlePopoverDismiss(tree, target_idx, false) catch {};
                    const prev_focus = tree.focused_node;
                    if (!tree.nodes.items[target_idx].disabled) {
                        tree.setFocus(self.focusTargetFor(tree, target_idx), false);
                    }
                    if (prev_focus != null and prev_focus != target_idx) {
                        self.clearFocusedEditState(tree, prev_focus.?) catch {};
                    }
                    if (input) |inp| {
                        self.onPointerDown(tree, target_id, inp) catch {};
                    }
                    return true;
                } else if (ev.button == 1) {
                    self.handleContextMenuOpen(tree, target_idx, ev.pointer_x, ev.pointer_y);
                    return true;
                }
                return false;
            },
            .pointer_move => {
                if (tree.pointer_capture_node) |cap_idx| {
                    if (input) |inp| {
                        if (inp.isMouseDown(.left)) {
                            if (tree.idOf(cap_idx)) |cid| {
                                self.onPointerDrag(tree, cid, inp) catch {};
                                return true;
                            }
                        }
                    }
                }
                self.handleMenubarHover(tree, target_idx);
                return true;
            },
            .pointer_up => {
                if (ev.button == 0) {
                    const suppressed = (self.suppressed_pointer_down_node != null and self.suppressed_pointer_down_node.? == target_id) or
                        (self.pending_pointer_down_node != null and self.pending_pointer_down_node.? == target_id);
                    self.suppressed_pointer_down_node = null;
                    self.pending_pointer_down_node = null;
                    if (suppressed) return false;
                    const hit_opt = tree.hitTest(ev.pointer_x, ev.pointer_y);
                    self.onPointerRelease(tree, target_id, hit_opt == target_idx) catch {};
                    return true;
                }
                return false;
            },
            .key_down, .text_input => {
                if (self.focused_input_handled_frame) return false;
                if (tree.focused_node) |f_idx| {
                    if (f_idx == target_idx) {
                        if (input) |inp| {
                            self.focused_input_handled_frame = true;
                            self.onFocusedInput(tree, target_id, inp, win_svc) catch {};
                            return true;
                        }
                    }
                }
                return false;
            },
            .cancel => {
                self.handlePopoverDismiss(tree, null, true) catch {};
                return true;
            },
            else => return false,
        }
    }

    /// Runs one interaction and runtime frame pass through `UiRuntime.stepWithInput` so
    /// `EventRouter` (`preventDefault()`), `BehaviorHost`, and `WidgetManager` share one pipeline.
    pub fn processFrameWithRuntime(
        self: *WidgetManager,
        rt: *ui_core.runtime.UiRuntime,
        input: *window.InputService,
        win_svc: ?*window.WindowService,
        dt_ms: f32,
        vw: f32,
        vh: f32,
        dpi: f32,
    ) !bool {
        self.event_queue.clear();
        self.pruneDeadBindings(&rt.tree);
        if (rt.tree.focused_node) |pf| {
            const before = pf;
            rt.tree.sanitizeFocus();
            if (rt.tree.focused_node == null) try self.clearFocusedEditState(&rt.tree, before);
        }

        const dt_s = if (std.math.isFinite(dt_ms)) std.math.clamp(dt_ms / 1000.0, 0.0, 0.25) else 0.0;
        rt.tree.frame_dt_s = dt_s;
        rt.tree.setViewport(vw, vh, dpi);
        rt.tree.layoutIfDirty(vw, vh);
        self.last_edit_consumed_undo = false;
        self.focused_input_handled_frame = false;

        const clicked = input.wasMouseClicked(.left);
        const down = input.isMouseDown(.left);
        const released = input.wasMouseReleased(.left);
        const hit_opt = rt.tree.hitTest(input.mouse_x, input.mouse_y);

        if (clicked) {
            self.suppressed_pointer_down_node = null;
            const ptr_idx = rt.tree.pointer_capture_node orelse hit_opt;
            self.pending_pointer_down_node = if (ptr_idx) |idx| rt.tree.idOf(idx) else null;
        } else {
            self.pending_pointer_down_node = null;
        }

        if (clicked and hit_opt == null) {
            try self.handlePopoverDismiss(&rt.tree, null, false);
            if (rt.tree.focused_node) |pf| {
                try self.clearFocusedEditState(&rt.tree, pf);
                rt.tree.setFocus(null, false);
            }
        }

        const snap = snapshotFromInput(input);
        var dctx = RuntimeDispatchCtx{ .input = input, .win_svc = win_svc };
        const adapter = struct {
            fn call(
                raw_mgr: ?*anyopaque,
                tree: *ui_core.UiTree,
                target_idx: usize,
                ev: *ui_core.event_router.UiEvent,
                user_data: ?*anyopaque,
            ) bool {
                const mgr: *WidgetManager = @ptrCast(@alignCast(raw_mgr orelse return false));
                const ctx_ptr: *RuntimeDispatchCtx = @ptrCast(@alignCast(user_data orelse return false));
                return mgr.handleRoutedEvent(tree, target_idx, ev, ctx_ptr.input, ctx_ptr.win_svc);
            }
        }.call;

        const consumed = try rt.stepWithInput(snap, self, adapter, &dctx, dt_s, vw, vh, dpi);
        if (self.pending_pointer_down_node) |sup_id| {
            self.suppressed_pointer_down_node = if (released) null else sup_id;
            self.pending_pointer_down_node = null;
        } else if (released) {
            self.suppressed_pointer_down_node = null;
        }

        const cursor_idx = rt.tree.pointer_capture_node orelse rt.tree.hovered_node;
        if (cursor_idx) |ci| {
            if (ci < rt.tree.nodes.items.len and rt.tree.nodes.items[ci].alive) {
                const hint = rt.tree.nodes.items[ci].cursor;
                input.setRequestedCursor(switch (hint) {
                    .default => .default,
                    .pointer => .pointer,
                    .text => .text,
                    .ew_resize => .ew_resize,
                    .nwse_resize => .nwse_resize,
                    .ns_resize => .ns_resize,
                    .grab => .grab,
                    .crosshair => .crosshair,
                });
            }
        }

        if (!self.last_edit_consumed_undo and input.modifiers.isShortcut()) {
            if (!input.modifiers.shift and input.wasKeyPressedOrRepeated(window.KeyCode.z)) {
                try self.applyGlobalUndo(&rt.tree);
            } else if (input.wasKeyPressedOrRepeated(window.KeyCode.y) or (input.modifiers.shift and input.wasKeyPressedOrRepeated(window.KeyCode.z))) {
                try self.applyGlobalRedo(&rt.tree);
            }
        }

        if (input.wasKeyPressed(window.KeyCode.escape)) self.dismissTooltips();
        self.syncTooltips(&rt.tree, dt_ms, down, vw, vh);
        try self.syncPopovers(&rt.tree, vw, vh);
        self.syncScrollbars(&rt.tree);
        self.syncModalFocus(&rt.tree);
        self.syncRoles(&rt.tree);
        self.runSyncHooks(&rt.tree, input, dt_ms);
        self.syncPreedit(&rt.tree, input);
        syncTextInputArea(&rt.tree, input);
        return consumed;
    }

    /// Runs one headless interaction & layout-sync pass over `tree` using a default ~60fps frame delta.
    pub fn processFrame(
        self: *WidgetManager,
        tree: *ui_core.UiTree,
        input: *window.InputService,
        win_svc: ?*window.WindowService,
        viewport_w: f32,
        viewport_h: f32,
    ) !void {
        return self.processFrameWithDt(tree, input, win_svc, viewport_w, viewport_h, 16.6667);
    }

    /// Removes bindings whose target `UiNodeId` is no longer alive in `tree`.
    pub fn pruneDeadBindings(self: *WidgetManager, tree: *const ui_core.UiTree) void {
        self.pruneDeadHooks(tree);
        var i: usize = 0;
        var removed = false;
        while (i < self.bindings.items.len) {
            if (tree.resolveId(self.bindings.items[i].node) == null) {
                const removed_binding = self.bindings.swapRemove(i);
                if (removed_binding.tag.len > 0) self.allocator.free(removed_binding.tag);
                removed = true;
            } else {
                i += 1;
            }
        }
        if (removed) {
            self.node_index.clearRetainingCapacity();
            for (self.bindings.items, 0..) |b, idx| {
                self.node_index.put(self.allocator, b.node, @intCast(idx)) catch {};
            }
        }
    }

    /// Runs one headless interaction & layout-sync pass over `tree` with explicit frame delta `dt_ms`.
    pub fn processFrameWithDt(
        self: *WidgetManager,
        tree: *ui_core.UiTree,
        input: *window.InputService,
        win_svc: ?*window.WindowService,
        viewport_w: f32,
        viewport_h: f32,
        dt_ms: f32,
    ) !void {
        self.clock_ms += dt_ms;
        self.event_queue.clear();
        self.pruneDeadBindings(tree);
        // Never keep keyboard focus on destroyed, hidden, or modal-blocked nodes.
        if (tree.focused_node) |pf| {
            const before = pf;
            tree.sanitizeFocus();
            if (tree.focused_node == null) try self.clearFocusedEditState(tree, before);
        }
        // Caret blinking is driven by real elapsed time, not by how often frames run.
        tree.frame_dt_s = if (std.math.isFinite(dt_ms)) std.math.clamp(dt_ms / 1000.0, 0.0, 0.25) else 0.0;

        const down = input.isMouseDown(.left);
        const clicked = input.wasMouseClicked(.left);
        const released = input.wasMouseReleased(.left);

        const active_before_release = tree.pointer_capture_node;
        const hit_opt = tree.hitTest(input.mouse_x, input.mouse_y);
        _ = tree.updatePointer(input.mouse_x, input.mouse_y, down, clicked, released);

        // Apply cursor hint from captured or hovered node.
        const cursor_idx = tree.pointer_capture_node orelse tree.hovered_node;
        if (cursor_idx) |ci| {
            if (ci < tree.nodes.items.len and tree.nodes.items[ci].alive) {
                const hint = tree.nodes.items[ci].cursor;
                input.setRequestedCursor(switch (hint) {
                    .default => .default,
                    .pointer => .pointer,
                    .text => .text,
                    .ew_resize => .ew_resize,
                    .nwse_resize => .nwse_resize,
                    .ns_resize => .ns_resize,
                    .grab => .grab,
                    .crosshair => .crosshair,
                });
            }
        }

        // Keyboard Tab navigation.
        if (input.wasKeyPressed(window.KeyCode.tab)) {
            const prev_focus = tree.focused_node;
            _ = tree.focusNext(input.modifiers.shift);
            if (prev_focus) |pf| {
                if (tree.focused_node != pf) {
                    try self.clearFocusedEditState(tree, pf);
                }
            }
        }

        // Scroll wheel over scrollable containers.
        if (@abs(input.scroll_y) > 0.001) {
            _ = tree.handleScroll(input.mouse_x, input.mouse_y, input.scroll_y);
        }

        // Dismiss open popovers on Escape or outside click.
        if (input.wasKeyPressed(window.KeyCode.escape) or clicked) {
            try self.handlePopoverDismiss(tree, hit_opt, input.wasKeyPressed(window.KeyCode.escape));
        }

        // Right-click opens matching context menu triggers at the pointer position.
        if (input.wasMouseClicked(.right)) {
            if (hit_opt) |h_idx| {
                self.handleContextMenuOpen(tree, h_idx, input.mouse_x, input.mouse_y);
            }
        }

        // Menubar hover-switching: if a menu in a menubar_group is open, hovering another opens it.
        if (hit_opt) |h_idx| {
            self.handleMenubarHover(tree, h_idx);
        }

        // Handle pointer click / release / drag across bindings.
        if (clicked) {
            const prev_focus = tree.focused_node;
            if (hit_opt) |h_idx| {
                if (!tree.nodes.items[h_idx].disabled) {
                    // Focus the nearest focusable (or widget-bound) ancestor; clicking plain
                    // chrome blurs the current focus instead of focusing a decorative node.
                    tree.setFocus(self.focusTargetFor(tree, h_idx), false);
                }
                if (prev_focus != null and prev_focus != h_idx) {
                    try self.clearFocusedEditState(tree, prev_focus.?);
                }
                if (tree.idOf(h_idx)) |hid| {
                    try self.onPointerDown(tree, hid, input);
                }
            } else if (prev_focus) |pf| {
                // Click on empty space: commit pending edits and release focus.
                try self.clearFocusedEditState(tree, pf);
                tree.setFocus(null, false);
            }
        }

        if (down and !clicked) {
            if (tree.pointer_capture_node) |cap_idx| {
                if (tree.idOf(cap_idx)) |cid| {
                    try self.onPointerDrag(tree, cid, input);
                }
            }
        }

        if (released) {
            const rel_target = active_before_release orelse hit_opt;
            if (rel_target) |r_idx| {
                if (tree.idOf(r_idx)) |rid| {
                    try self.onPointerRelease(tree, rid, hit_opt == r_idx);
                }
            }
        }

        // Route keyboard & text input to focused widget.
        self.last_edit_consumed_undo = false;
        if (tree.focused_node) |f_idx| {
            if (f_idx < tree.nodes.items.len and tree.nodes.items[f_idx].alive and !tree.nodes.items[f_idx].disabled) {
                if (tree.idOf(f_idx)) |fid| {
                    try self.onFocusedInput(tree, fid, input, win_svc);
                }
            }
        }

        // Global editor/widget Undo (Ctrl+Z) and Redo (Ctrl+Y / Ctrl+Shift+Z) when not consumed by active text edit.
        if (!self.last_edit_consumed_undo and input.modifiers.isShortcut()) {
            if (!input.modifiers.shift and input.wasKeyPressedOrRepeated(window.KeyCode.z)) {
                try self.applyGlobalUndo(tree);
            } else if (input.wasKeyPressedOrRepeated(window.KeyCode.y) or (input.modifiers.shift and input.wasKeyPressedOrRepeated(window.KeyCode.z))) {
                try self.applyGlobalRedo(tree);
            }
        }

        // Update popovers, tooltips, and scrollbars geometry after state updates.
        if (input.wasKeyPressed(window.KeyCode.escape)) self.dismissTooltips();
        self.syncTooltips(tree, dt_ms, down, viewport_w, viewport_h);
        try self.syncPopovers(tree, viewport_w, viewport_h);
        self.syncScrollbars(tree);
        self.syncModalFocus(tree);
        self.syncRoles(tree);
        self.runSyncHooks(tree, input, dt_ms);
        self.syncPreedit(tree, input);
        syncTextInputArea(tree, input);
    }

    fn syncPreedit(self: *WidgetManager, tree: *ui_core.UiTree, input: *const window.InputService) void {
        const has_valid_focus = tree.focusedCaretRect() != null;
        var managed_focused = false;
        var active_edit: ?*const text_edit.TextEditState = null;
        for (self.bindings.items) |*binding| {
            const idx = tree.resolveId(binding.node);
            const focused = if (idx) |i| has_valid_focus and tree.focused_node == i else false;
            switch (binding.behavior) {
                .text_input => |*text| {
                    text.edit.syncPreedit(input, focused);
                    if (focused) {
                        managed_focused = true;
                        if (text.edit.preedit_len > 0) active_edit = &text.edit;
                    }
                },
                .number_input => |*number| {
                    const editing_focused = focused and number.mode == .editing;
                    number.edit.syncPreedit(input, editing_focused);
                    if (focused) {
                        managed_focused = true;
                        if (editing_focused and number.edit.preedit_len > 0) active_edit = &number.edit;
                    }
                },
                else => {},
            }
        }
        if (!has_valid_focus) {
            tree.clearPreedit();
        } else if (active_edit) |edit| {
            tree.setPreedit(edit.preedit[0..edit.preedit_len], edit.preedit_start, edit.preedit_selection_len);
        } else if (managed_focused) {
            tree.clearPreedit();
        }
    }

    fn syncTextInputArea(tree: *const ui_core.UiTree, input: *window.InputService) void {
        const rect = tree.focusedCaretRect() orelse {
            input.setTextInputArea(null);
            return;
        };
        // Invalid authoring geometry must not trap while converting to the
        // platform's signed integer coordinate contract.
        for ([_]f32{ rect.x, rect.y, rect.width, rect.height }) |value| {
            if (!std.math.isFinite(value) or value < -2147483520 or value > 2147483520) {
                input.setTextInputArea(null);
                return;
            }
        }
        input.setTextInputArea(.{
            .x = @intFromFloat(@floor(rect.x)),
            .y = @intFromFloat(@floor(rect.y)),
            .width = @intFromFloat(@max(1, @ceil(rect.width))),
            .height = @intFromFloat(@max(1, @ceil(rect.height))),
        });
    }

    fn findBindingForAncestors(self: *WidgetManager, tree: *const ui_core.UiTree, start_node: ui_core.UiNodeId) ?*WidgetBinding {
        var cur_idx = tree.resolveId(start_node);
        while (cur_idx) |idx| {
            if (tree.idOf(idx)) |nid| {
                if (self.findByNode(nid)) |b| return b;
            }
            cur_idx = tree.nodes.items[idx].parent;
        }
        return null;
    }

    fn handlePopoverDismiss(self: *WidgetManager, tree: *ui_core.UiTree, hit_opt: ?usize, esc_pressed: bool) !void {
        for (self.bindings.items) |*b| {
            switch (b.behavior) {
                .popover => |*pop| {
                    if (!pop.open) continue;
                    const p_idx = tree.resolveId(b.node) orelse continue;
                    var should_close = esc_pressed;
                    if (!should_close and pop.dismiss_on_outside) {
                        const hit_inside = if (hit_opt) |hi|
                            tree.isInScope(hi, p_idx) or
                                (if (tree.resolveId(pop.anchor)) |ai| isDescendantOrSelf(tree, hi, ai) else false)
                        else
                            false;
                        if (!hit_inside) should_close = true;
                    }
                    if (should_close) {
                        pop.open = false;
                        pop.was_open = false;
                        tree.nodes.items[p_idx].style.visible = false;
                        if (pop.restore_focus) |rf| {
                            if (tree.resolveId(rf)) |rf_idx| {
                                if (tree.nodes.items[rf_idx].alive and tree.nodes.items[rf_idx].style.visible and !tree.nodes.items[rf_idx].disabled) {
                                    tree.setFocus(rf_idx, esc_pressed);
                                }
                            }
                            pop.restore_focus = null;
                        }
                        try self.event_queue.push(.{
                            .node = b.node,
                            .tag = b.tag,
                            .payload = .{ .close_requested = {} },
                        });
                    }
                },
                else => {},
            }
        }
    }

    /// Nearest ancestor-or-self of `idx` that can take focus: a focusable node or one with a widget
    /// binding (sliders and similar `.custom` nodes are bound but not flagged focusable).
    fn focusTargetFor(self: *WidgetManager, tree: *ui_core.UiTree, idx: usize) ?usize {
        var cur: ?usize = idx;
        while (cur) |i| {
            if (i >= tree.nodes.items.len) return null;
            const n = &tree.nodes.items[i];
            if (n.alive and !n.disabled) {
                if (n.focusable) return i;
                if (tree.idOf(i)) |nid| {
                    if (self.findByNode(nid) != null) return i;
                }
            }
            cur = n.parent;
        }
        return null;
    }

    fn clearFocusedEditState(self: *WidgetManager, tree: *ui_core.UiTree, node_idx: usize) !void {
        const nid = tree.idOf(node_idx) orelse return;
        const b = self.findByNode(nid) orelse return;
        switch (b.behavior) {
            .number_input => try self.commitEditingNumberInput(tree, node_idx),
            .text_input => |*ti| ti.edit.clearSelection(tree, node_idx),
            else => {},
        }
        tree.clearPreedit();
    }

    /// Parses the edit buffer, clamps it, leaves editing mode, records undo, and emits the final
    /// value event. Shared by Enter, Tab, and click-away so every confirmation path behaves alike.
    /// Unparsable or non-finite text keeps the previous value.
    fn commitEditingNumberInput(self: *WidgetManager, tree: *ui_core.UiTree, node_idx: usize) !void {
        const nid = tree.idOf(node_idx) orelse return;
        const b = self.findByNode(nid) orelse return;
        if (b.behavior != .number_input) return;
        var ni = &b.behavior.number_input;
        if (ni.mode != .editing) return;
        const prev_val = ni.value;
        const text = tree.nodes.items[node_idx].text;
        // The text shows fewer digits than the value has, so unedited text must not replace it.
        if (std.hash.Wyhash.hash(0, text) != ni.edit_start) {
            if (ni.units.parse(text)) |typed| {
                ni.value = events.NumericValue.fromF64(prev_val, numericRules(ni).typed(typed, isInteger(prev_val)));
            }
        }
        ni.mode = .idle;
        tree.nodes.items[node_idx].kind = .custom;
        ni.edit.clearSelection(tree, node_idx);
        self.undo_history.push(.{ .widget_numeric = .{ .node = nid, .prev = prev_val, .next = ni.value } });
        try self.event_queue.push(.{ .node = nid, .tag = b.tag, .is_final = true, .payload = .{ .value_numeric = ni.value } });
    }

    fn numericRules(ni: anytype) events.NumericRules {
        return .{ .hard = ni.range, .soft = ni.soft_range, .step = ni.step, .snap_to_step = ni.snap_to_step, .wrap = ni.wrap };
    }

    fn isInteger(value: events.NumericValue) bool {
        return value == .i32 or value == .i64;
    }

    /// Turns a numeric input into a text field that shows the number without its unit.
    fn beginNumberEdit(tree: *ui_core.UiTree, idx: usize, ni: anytype) void {
        const text = tree.nodes.items[idx].text;
        const suffix = ni.units.suffix;
        if (suffix.len > 0 and std.mem.endsWith(u8, text, suffix)) {
            var buf: [64]u8 = undefined;
            const len = @min(buf.len, text.len - suffix.len);
            @memcpy(buf[0..len], text[0..len]);
            tree.setNodeText(idx, buf[0..len]) catch return;
        }
        ni.mode = .editing;
        ni.edit_start = std.hash.Wyhash.hash(0, tree.nodes.items[idx].text);
        tree.nodes.items[idx].kind = .textbox;
    }

    /// Moves a numeric input by `count` steps, as its step buttons and the arrow keys do.
    fn stepNumber(self: *WidgetManager, b: *WidgetBinding, count: f64) !void {
        const ni = &b.behavior.number_input;
        const prev = ni.value;
        const integer = isInteger(prev);
        const unit: f64 = if (integer) (if (ni.snap_to_step) @max(1, ni.step) else 1) else if (ni.step > 0) ni.step else 0.1;
        const next = numericRules(ni).stepped(prev.asF64() + count * unit, prev.asF64(), integer);
        ni.value = events.NumericValue.fromF64(prev, next);
        self.undo_history.push(.{ .widget_numeric = .{ .node = b.node, .prev = prev, .next = ni.value } });
        try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .is_final = true, .payload = .{ .value_numeric = ni.value } });
    }

    fn isDescendantOrSelf(tree: *const ui_core.UiTree, node_idx: usize, ancestor_idx: usize) bool {
        var cur: ?usize = node_idx;
        while (cur) |idx| {
            if (idx == ancestor_idx) return true;
            if (idx >= tree.nodes.items.len) break;
            cur = tree.nodes.items[idx].parent;
        }
        return false;
    }

    fn onPointerDown(self: *WidgetManager, tree: *ui_core.UiTree, hit_id: ui_core.UiNodeId, input: *const window.InputService) !void {
        const b = self.findBindingForAncestors(tree, hit_id) orelse return;
        const idx = tree.resolveId(b.node) orelse return;
        if (tree.nodes.items[idx].disabled) return;

        switch (b.behavior) {
            .button => |btn| {
                if (btn.activate_on_press) {
                    try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .activate = {} } });
                }
            },
            .checkbox => |*cb| {
                if (cb.fast_click) {
                    const next = !cb.checked;
                    if (cb.auto_update) {
                        cb.checked = next;
                        tree.nodes.items[idx].checked = next;
                    }
                    try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .value_bool = next } });
                }
            },
            .radio => |*rd| {
                if (rd.fast_click) {
                    try self.selectRadio(tree, b, rd, idx);
                }
            },
            .disclosure => |*disc| {
                try self.selectTreeRow(tree, idx, input.modifiers);
                // Modified clicks only change the selection.
                if ((input.modifiers.ctrl or input.modifiers.shift) and tree.nodes.items[idx].role == .tree_item) return;
                const next = !disc.expanded;
                if (disc.auto_update) {
                    disc.expanded = next;
                    tree.nodes.items[idx].expanded = next;
                    if (disc.target_body) |body_id| {
                        if (tree.resolveId(body_id)) |bi| tree.nodes.items[bi].style.visible = next;
                    }
                }
                try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .expanded = next } });
            },
            .slider => |*sl| {
                sl.drag_start = sl.value;
                sl.dragging = true;
                tree.pointer_capture_node = idx;
                try self.updateSliderFromPointer(tree, b.node, b.tag, sl, idx, input.mouse_x, input.mouse_y, false);
            },
            .number_input => |*ni| {
                ni.drag_accum_px = 0;
                ni.drag_start_val = ni.value.asF64();
                ni.drag_val = ni.drag_start_val;
                if (ni.mode != .editing) {
                    ni.mode = .dragging;
                    tree.pointer_capture_node = idx;
                }
            },
            .scrollbar => |*sb| {
                sb.dragging = true;
                tree.pointer_capture_node = idx;
                self.updateScrollbarFromPointer(tree, sb, idx, input.mouse_x, input.mouse_y);
            },
            .list_item => |li| try self.selectListItem(tree, li, input.modifiers),
            .menu_trigger => |mt| self.toggleMenu(tree, b.node, mt.menubar_group, mt.popup_node),
            .range_slider => |*rs| {
                const rect = tree.nodes.items[idx].layout;
                const w = @max(@as(f32, 1.0), rect.width);
                const t_ptr = std.math.clamp((input.mouse_x - rect.x) / w, 0.0, 1.0);
                const span = @max(@as(f64, 1e-6), rs.range.max - rs.range.min);
                const min_t: f32 = @floatCast(std.math.clamp((rs.min_val - rs.range.min) / span, 0.0, 1.0));
                const max_t: f32 = @floatCast(std.math.clamp((rs.max_val - rs.range.min) / span, 0.0, 1.0));
                rs.active_thumb = if (@abs(t_ptr - min_t) <= @abs(t_ptr - max_t)) .min else .max;
                tree.pointer_capture_node = idx;
                try self.updateRangeSliderFromPointer(tree, b.node, b.tag, rs, idx, input.mouse_x, false);
            },
            .keybind_input => |*kb| {
                kb.listening = !kb.listening;
                if (kb.listening) {
                    try tree.setNodeText(idx, "Press a key...");
                } else {
                    try self.applyKeybindLabel(tree, idx, kb);
                }
            },
            .menu_item => try self.chooseMenuItem(tree, b),
            .split_handle => |*sh| {
                const r = tree.nodes.items[idx].layout;
                sh.grab = if (sh.stacked) input.mouse_y - r.y else input.mouse_x - r.x;
                tree.pointer_capture_node = idx;
            },
            .resize_handle => |*rh| {
                const target = tree.resolveId(rh.target) orelse return;
                const r = tree.nodes.items[target].layout;
                rh.grab = .{ input.mouse_x - (r.x + r.width), input.mouse_y - (r.y + r.height) };
                tree.pointer_capture_node = idx;
            },
            .move_handle => |*mh| {
                const target = tree.resolveId(mh.target) orelse return;
                const r = tree.nodes.items[target].layout;
                mh.grab = .{ input.mouse_x - r.x, input.mouse_y - r.y };
                tree.pointer_capture_node = idx;
            },
            .color_plane => |*cp| {
                cp.dragging = true;
                tree.pointer_capture_node = idx;
                try self.updateColorPlaneFromPointer(tree, b.node, b.tag, cp, idx, input.mouse_x, input.mouse_y, false);
            },
            .color_wheel => |*cw| {
                const rect = tree.nodes.items[idx].layout;
                const sz = @min(rect.width, rect.height);
                const cx = rect.x + rect.width * 0.5;
                const cy = rect.y + rect.height * 0.5;
                const dx = input.mouse_x - cx;
                const dy = input.mouse_y - cy;
                const dist = @sqrt(dx * dx + dy * dy);
                const outer_r = sz * 0.5;
                const inner_r = @max(@as(f32, 2.0), outer_r - cw.ring_width);
                cw.drag_part = if (dist >= inner_r - 2.0) .ring else .triangle;
                tree.pointer_capture_node = idx;
                try self.updateColorWheelFromPointer(tree, b.node, b.tag, cw, idx, input.mouse_x, input.mouse_y, false);
            },
            .number_stepper => |st_b| {
                if (self.findByNode(st_b.target_input)) |ni_b| {
                    if (ni_b.behavior == .number_input) {
                        const target = tree.resolveId(st_b.target_input) orelse return;
                        if (!tree.nodes.items[target].disabled) try self.stepNumber(ni_b, @floatFromInt(st_b.dir));
                    }
                }
            },
            .tabs => |tb| {
                if (tb.activate_on_press) try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .activate = {} } });
                try self.selectTab(tree, b.node);
            },
            .text_input => |*ti| {
                ti.edit.clearPreedit();
                if (tree.focused_node == idx) {
                    // `setFocus` left the caret at the end; place it under the pointer.
                    const at = tree.textOffsetAt(idx, input.mouse_x, input.mouse_y);
                    switch (self.countPress(b.node, input.mouse_x, input.mouse_y)) {
                        1 => {
                            tree.setTextCursor(at, input.modifiers.shift);
                            tree.pointer_capture_node = idx;
                        },
                        // No capture: a drag would replace the word or full selection.
                        2 => tree.selectWordAt(at),
                        else => _ = tree.selectAll(),
                    }
                }
            },
            else => {},
        }
    }

    fn toggleMenu(self: *WidgetManager, tree: *ui_core.UiTree, trigger: ui_core.UiNodeId, group: u32, popup: ui_core.UiNodeId) void {
        if (group > 0) self.closeMenubarGroupExcept(tree, group, trigger);
        const pop_b = self.findByNode(popup) orelse return;
        if (pop_b.behavior != .popover) return;
        const next = !pop_b.behavior.popover.open;
        pop_b.behavior.popover.open = next;
        pop_b.behavior.popover.anchor_point = null;
        if (tree.resolveId(popup)) |pi| tree.nodes.items[pi].style.visible = next;
    }

    /// Selects the tab bound to `node` within its list and shows only its panel.
    pub fn selectTab(self: *WidgetManager, tree: *ui_core.UiTree, node: ui_core.UiNodeId) !void {
        const b = self.findByNode(node) orelse return;
        if (b.behavior != .tabs) return;
        const list = b.behavior.tabs.list;
        const index = b.behavior.tabs.active_tab;
        if (b.behavior.tabs.auto_update) {
            for (self.bindings.items) |other| {
                if (other.behavior != .tabs) continue;
                const same = if (list) |l| other.behavior.tabs.list != null and std.meta.eql(other.behavior.tabs.list.?, l) else std.meta.eql(other.node, node);
                if (!same) continue;
                const on = std.meta.eql(other.node, node);
                if (tree.resolveId(other.node)) |i| tree.nodes.items[i].selected = on;
                if (other.behavior.tabs.panel) |panel| {
                    if (tree.resolveId(panel)) |pi| tree.nodes.items[pi].style.visible = on;
                }
            }
            tree.markLayoutDirty();
        }
        try self.event_queue.push(.{ .node = list orelse node, .tag = b.tag, .payload = .{ .value_index = index } });
    }

    /// Closes `popup` and every popup it was opened from.
    fn closeMenuChain(self: *WidgetManager, tree: *ui_core.UiTree, popup: ui_core.UiNodeId) void {
        var current: ?ui_core.UiNodeId = popup;
        var guard: usize = 0;
        while (current) |id| : (guard += 1) {
            if (guard > 16) return;
            const pop_b = self.findByNode(id) orelse return;
            if (pop_b.behavior != .popover) return;
            pop_b.behavior.popover.open = false;
            if (tree.resolveId(id)) |pi| tree.nodes.items[pi].style.visible = false;
            const anchor = self.findByNode(pop_b.behavior.popover.anchor) orelse return;
            current = if (anchor.behavior == .menu_trigger) anchor.behavior.menu_trigger.submenu_of else null;
        }
    }

    fn resizeSplit(self: *WidgetManager, tree: *ui_core.UiTree, b: *WidgetBinding, delta: f32) !void {
        const sh = b.behavior.split_handle;
        const before = tree.resolveId(sh.before) orelse return;
        const after = tree.resolveId(sh.after) orelse return;
        const a = tree.nodes.items[before].layout;
        const c = tree.nodes.items[after].layout;
        const size_a = if (sh.stacked) a.height else a.width;
        const size_b = if (sh.stacked) c.height else c.width;
        const total = size_a + size_b;
        if (total <= 0) return;
        const min = @min(sh.min_px, total * 0.5);
        const next = std.math.clamp(size_a + delta, min, total - min);
        // Both panes grow from the same free space, so weights in pixels keep the sizes.
        if (sh.stacked) {
            tree.nodes.items[before].style.height_spec = .{ .grow = next };
            tree.nodes.items[after].style.height_spec = .{ .grow = total - next };
        } else {
            tree.nodes.items[before].style.width_spec = .{ .grow = next };
            tree.nodes.items[after].style.width_spec = .{ .grow = total - next };
        }
        tree.markLayoutDirty();
        try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .value_f64 = next / total } });
    }

    /// Gives `target` a new size, pinning its current top-left corner so it does not re-centre.
    fn resizeTarget(tree: *ui_core.UiTree, target: ui_core.UiNodeId, width: f32, height: f32, min: [2]f32) void {
        const idx = tree.resolveId(target) orelse return;
        const r = tree.nodes.items[idx].layout;
        moveTarget(tree, target, r.x, r.y);
        const node = &tree.nodes.items[idx];
        node.style.width = @max(min[0], width);
        node.style.height = @max(min[1], height);
        node.style.width_spec = null;
        node.style.height_spec = null;
        tree.markLayoutDirty();
    }

    fn moveTarget(tree: *ui_core.UiTree, target: ui_core.UiNodeId, x: f32, y: f32) void {
        const idx = tree.resolveId(target) orelse return;
        const node = &tree.nodes.items[idx];
        const origin = if (node.parent) |p| tree.nodes.items[p].layout else ui_core.Rect{ .x = 0, .y = 0, .width = 0, .height = 0 };
        // A panel that was placed by its parent's layout keeps its size once it floats.
        if (node.style.position != .absolute) {
            node.style.width = node.layout.width;
            node.style.height = node.layout.height;
            node.style.position = .absolute;
        }
        node.style.left = x - origin.x;
        node.style.top = y - origin.y;
        tree.markLayoutDirty();
    }

    /// Applies a click on a row of a tree view: replace, `Ctrl` toggle or `Shift` range. The range starts at the last
    /// row chosen without `Shift`, or at the first selected row when that one is no longer selected.
    fn selectTreeRow(self: *WidgetManager, tree: *ui_core.UiTree, row: usize, mods: window.KeyModifiers) !void {
        const root = treeRootOf(tree, row) orelse return;
        var anchor: ?usize = null;
        for (self.bindings.items, 0..) |b, i| {
            if (b.behavior != .disclosure) continue;
            const idx = tree.resolveId(b.node) orelse continue;
            if (treeRootOf(tree, idx) != root or !tree.nodes.items[idx].selected) continue;
            if (b.behavior.disclosure.range_anchor) {
                anchor = i;
                break;
            }
            if (idx != row and anchor == null) anchor = i;
        }
        const extending = mods.shift and !mods.ctrl and anchor != null;
        var in_range = false;
        for (self.bindings.items, 0..) |*b, i| {
            if (b.behavior != .disclosure) continue;
            const idx = tree.resolveId(b.node) orelse continue;
            if (treeRootOf(tree, idx) != root) continue;
            b.behavior.disclosure.range_anchor = if (extending) i == anchor.? else idx == row;
            const node = &tree.nodes.items[idx];
            if (mods.ctrl) {
                if (idx == row) node.selected = !node.selected;
            } else if (extending) {
                const edge = i == anchor.? or idx == row;
                const inside = in_range or edge;
                node.selected = inside and tree.isEffectivelyVisible(idx);
                if (edge and anchor.? != i or edge and idx != row) in_range = !in_range;
            } else {
                node.selected = idx == row;
            }
        }
        try self.event_queue.push(.{ .node = tree.idOf(root).?, .payload = .{ .value_index = row } });
    }

    fn treeRootOf(tree: *const ui_core.UiTree, idx: usize) ?usize {
        var cur: ?usize = idx;
        while (cur) |i| : (cur = tree.nodes.items[i].parent) {
            if (tree.nodes.items[i].role == .tree) return i;
        }
        return null;
    }

    fn focusTreeRow(self: *WidgetManager, tree: *ui_core.UiTree, current: usize, move: Move, mods: window.KeyModifiers) !void {
        const root = treeRootOf(tree, current) orelse return;
        var first: ?usize = null;
        var last: ?usize = null;
        var previous: ?usize = null;
        var following: ?usize = null;
        var seen = false;
        // Bindings are created in row order, which for a tree view is top to bottom.
        for (self.bindings.items) |b| {
            if (b.behavior != .disclosure) continue;
            const idx = tree.resolveId(b.node) orelse continue;
            if (treeRootOf(tree, idx) != root or !tree.isEffectivelyVisible(idx)) continue;
            if (first == null) first = idx;
            if (idx == current) seen = true else if (!seen) previous = idx else if (following == null) following = idx;
            last = idx;
        }
        const target = switch (move) {
            .first => first,
            .last => last,
            .next => following,
            .previous => previous,
        } orelse return;
        tree.setFocus(target, true);
        if (!mods.ctrl) try self.selectTreeRow(tree, target, .{ .shift = mods.shift });
    }

    fn chooseMenuItem(self: *WidgetManager, tree: *ui_core.UiTree, b: *const WidgetBinding) !void {
        const mi = b.behavior.menu_item;
        const idx = tree.resolveId(b.node) orelse return;
        if (mi.select_trigger) |st_id| {
            if (tree.resolveId(st_id)) |ti| {
                try tree.setNodeText(ti, tree.nodes.items[idx].text);
            }
            if (self.findByNode(st_id)) |tb| {
                if (tb.behavior == .menu_trigger) tb.behavior.menu_trigger.selected_index = mi.index;
            }
            try self.event_queue.push(.{ .node = st_id, .tag = b.tag, .payload = .{ .value_index = mi.index } });
        }
        switch (mi.check) {
            .none => {},
            .checkbox => tree.nodes.items[idx].checked = !tree.nodes.items[idx].checked,
            .radio => for (self.bindings.items) |other| {
                if (other.behavior != .menu_item or other.behavior.menu_item.radio_group != mi.radio_group) continue;
                if (tree.resolveId(other.node)) |oi| tree.nodes.items[oi].checked = oi == idx;
            },
        }
        if (mi.check != .none) {
            try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .value_bool = tree.nodes.items[idx].checked } });
        }
        try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .activate = {} } });
        self.closeMenuChain(tree, mi.popup_node);
    }

    fn activationPressed(input: *const window.InputService) bool {
        return input.wasKeyPressed(window.KeyCode.enter) or input.wasKeyPressed(window.KeyCode.space);
    }

    const double_click_ms = 400;

    /// Number of consecutive presses on `node` at about the same place, from 1 to 3.
    fn countPress(self: *WidgetManager, node: ui_core.UiNodeId, x: f32, y: f32) u8 {
        const last = &self.last_press;
        const repeated = last.node != null and std.meta.eql(last.node.?, node) and
            self.clock_ms - last.ms <= double_click_ms and @abs(x - last.x) <= 4 and @abs(y - last.y) <= 4;
        const count: u8 = if (repeated) @min(last.count + 1, 3) else 1;
        last.* = .{ .node = node, .x = x, .y = y, .ms = self.clock_ms, .count = count };
        return count;
    }

    fn selectListItem(self: *WidgetManager, tree: *ui_core.UiTree, li: anytype, mods: window.KeyModifiers) !void {
        const lb_bind = self.findByNode(li.listbox_node) orelse return;
        if (lb_bind.behavior != .listbox) return;
        const box = &lb_bind.behavior.listbox;
        if (box.auto_update) {
            box.selected_index = li.index;
            if (box.multiple and mods.shift) {
                const anchor = box.anchor orelse li.index;
                for (self.bindings.items) |b| {
                    if (b.behavior != .list_item or !std.meta.eql(b.behavior.list_item.listbox_node, li.listbox_node)) continue;
                    const i = b.behavior.list_item.index;
                    const inside = i >= @min(anchor, li.index) and i <= @max(anchor, li.index);
                    if (tree.resolveId(b.node)) |ni| {
                        tree.nodes.items[ni].selected = inside or (mods.ctrl and tree.nodes.items[ni].selected);
                    }
                }
                box.anchor = anchor;
            } else if (box.multiple and mods.ctrl) {
                for (self.bindings.items) |b| {
                    if (b.behavior != .list_item or !std.meta.eql(b.behavior.list_item.listbox_node, li.listbox_node)) continue;
                    if (b.behavior.list_item.index != li.index) continue;
                    if (tree.resolveId(b.node)) |ni| tree.nodes.items[ni].selected = !tree.nodes.items[ni].selected;
                }
                box.anchor = li.index;
            } else {
                box.anchor = li.index;
                self.syncListboxSelection(tree, li.listbox_node, li.index);
            }
        }
        try self.event_queue.push(.{ .node = li.listbox_node, .tag = lb_bind.tag, .payload = .{ .value_index = li.index } });
    }

    fn onPointerDrag(self: *WidgetManager, tree: *ui_core.UiTree, cap_id: ui_core.UiNodeId, input: *const window.InputService) !void {
        const b = self.findByNode(cap_id) orelse return;
        const idx = tree.resolveId(b.node) orelse return;
        if (tree.nodes.items[idx].disabled) return;

        switch (b.behavior) {
            .split_handle => |sh| {
                const r = tree.nodes.items[idx].layout;
                const delta = if (sh.stacked) input.mouse_y - r.y - sh.grab else input.mouse_x - r.x - sh.grab;
                if (delta != 0) try self.resizeSplit(tree, b, delta);
            },
            .move_handle => |mh| moveTarget(tree, mh.target, input.mouse_x - mh.grab[0], input.mouse_y - mh.grab[1]),
            .resize_handle => |rh| {
                const target = tree.resolveId(rh.target) orelse return;
                const r = tree.nodes.items[target].layout;
                resizeTarget(tree, rh.target, input.mouse_x - rh.grab[0] - r.x, input.mouse_y - rh.grab[1] - r.y, rh.min);
            },
            .text_input => {
                if (tree.focused_node == idx) tree.setTextCursor(tree.textOffsetAt(idx, input.mouse_x, input.mouse_y), true);
            },
            .slider => |*sl| {
                if (sl.dragging) {
                    try self.updateSliderFromPointer(tree, b.node, b.tag, sl, idx, input.mouse_x, input.mouse_y, false);
                }
            },
            .number_input => |*ni| {
                if (ni.mode == .dragging and @abs(input.mouse_delta_x) > 0.0) {
                    ni.drag_accum_px += @abs(input.mouse_delta_x);
                    const mult: f64 = if (input.modifiers.shift) 0.1 else if (input.modifiers.ctrl) 5.0 else 1.0;
                    const base_step: f64 = switch (ni.value) {
                        .i32, .i64 => @max(ni.step, 0.5),
                        .f32, .f64 => if (ni.step > 0) ni.step else 0.1,
                    };
                    const delta = @as(f64, input.mouse_delta_x) * base_step * mult;
                    const rules = numericRules(ni);
                    const integer = isInteger(ni.value);
                    // The raw position keeps moving below the snapping, but stops at the limits.
                    ni.drag_val += delta;
                    const next = rules.stepped(ni.drag_val, ni.drag_start_val, integer);
                    if (!ni.wrap) {
                        const low = if (ni.soft_range) |s| @min(s.min, ni.drag_start_val) else ni.range.min;
                        const high = if (ni.soft_range) |s| @max(s.max, ni.drag_start_val) else ni.range.max;
                        ni.drag_val = @max(low, @min(high, ni.drag_val));
                    }
                    const next_typed = events.NumericValue.fromF64(ni.value, next);
                    if (ni.auto_update) {
                        ni.value = next_typed;
                    }
                    try self.event_queue.push(.{
                        .node = b.node,
                        .tag = b.tag,
                        .is_final = false,
                        .payload = .{ .value_numeric = next_typed },
                    });
                }
            },
            .scrollbar => |*sb| {
                if (sb.dragging) {
                    self.updateScrollbarFromPointer(tree, sb, idx, input.mouse_x, input.mouse_y);
                }
            },
            .color_plane => |*cp| {
                if (cp.dragging) {
                    try self.updateColorPlaneFromPointer(tree, b.node, b.tag, cp, idx, input.mouse_x, input.mouse_y, false);
                }
            },
            .color_wheel => |*cw| {
                if (cw.drag_part != .none) {
                    try self.updateColorWheelFromPointer(tree, b.node, b.tag, cw, idx, input.mouse_x, input.mouse_y, false);
                }
            },
            .range_slider => |*rs| {
                if (rs.active_thumb != .none) {
                    try self.updateRangeSliderFromPointer(tree, b.node, b.tag, rs, idx, input.mouse_x, false);
                }
            },
            else => {},
        }
    }

    fn onPointerRelease(self: *WidgetManager, tree: *ui_core.UiTree, rel_id: ui_core.UiNodeId, inside_on_release: bool) !void {
        const b = self.findBindingForAncestors(tree, rel_id) orelse return;
        const idx = tree.resolveId(b.node) orelse return;
        if (tree.nodes.items[idx].disabled) return;

        switch (b.behavior) {
            .button => |btn| {
                if (!btn.activate_on_press and inside_on_release) {
                    try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .activate = {} } });
                }
            },
            .checkbox => |*cb| {
                if (!cb.fast_click and inside_on_release) {
                    const prev = cb.checked;
                    const next = !prev;
                    if (cb.auto_update) {
                        cb.checked = next;
                        tree.nodes.items[idx].checked = next;
                        self.undo_history.push(.{ .widget_bool = .{ .node = b.node, .prev = prev, .next = next } });
                    }
                    try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .value_bool = next } });
                }
            },
            .radio => |*rd| {
                if (!rd.fast_click and inside_on_release) {
                    try self.selectRadio(tree, b, rd, idx);
                }
            },
            .slider => |*sl| {
                if (sl.dragging) {
                    sl.dragging = false;
                    if (sl.value != sl.drag_start) {
                        self.undo_history.push(.{ .widget_f64 = .{ .node = b.node, .prev = sl.drag_start, .next = sl.value } });
                    }
                    try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .is_final = true, .payload = .{ .value_f64 = sl.value } });
                }
            },
            .number_input => |*ni| {
                if (ni.mode == .dragging) {
                    if (ni.drag_accum_px < 2.0 and inside_on_release) {
                        beginNumberEdit(tree, idx, ni);
                        tree.setFocus(idx, false);
                    } else {
                        ni.mode = .idle;
                        const prev_v = events.NumericValue.fromF64(ni.value, ni.drag_start_val);
                        if (@abs(ni.value.asF64() - ni.drag_start_val) > 1e-6) {
                            self.undo_history.push(.{ .widget_numeric = .{ .node = b.node, .prev = prev_v, .next = ni.value } });
                        }
                        try self.event_queue.push(.{
                            .node = b.node,
                            .tag = b.tag,
                            .is_final = true,
                            .payload = .{ .value_numeric = ni.value },
                        });
                    }
                }
            },
            .scrollbar => |*sb| sb.dragging = false,
            .color_plane => |*cp| {
                if (cp.dragging) {
                    cp.dragging = false;
                    try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .is_final = true, .payload = .{ .value_vec2 = .{ cp.x_val, cp.y_val } } });
                }
            },
            .color_wheel => |*cw| {
                if (cw.drag_part != .none) {
                    cw.drag_part = .none;
                    const col = color.hwbaToSrgba(.{ .h = cw.hue_deg, .w = cw.whiteness, .b = cw.blackness, .a = 1.0 });
                    try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .is_final = true, .payload = .{ .value_color = col } });
                }
            },
            .range_slider => |*rs| {
                if (rs.active_thumb != .none) {
                    rs.active_thumb = .none;
                    try self.event_queue.push(.{
                        .node = b.node,
                        .tag = b.tag,
                        .is_final = true,
                        .payload = .{ .value_vec2 = .{ @floatCast(rs.min_val), @floatCast(rs.max_val) } },
                    });
                }
            },
            else => {},
        }
    }

    fn selectRadio(self: *WidgetManager, tree: *ui_core.UiTree, b: *WidgetBinding, rd: anytype, idx: usize) !void {
        const gid = rd.group_id;
        if (rd.auto_update) {
            for (self.bindings.items) |*other| {
                if (other.behavior == .radio and other.behavior.radio.group_id == gid) {
                    const is_target = std.meta.eql(other.node, b.node);
                    other.behavior.radio.checked = is_target;
                    if (tree.resolveId(other.node)) |oi| {
                        tree.nodes.items[oi].checked = is_target;
                    }
                }
            }
        }
        _ = idx;
        try self.event_queue.push(.{ .node = b.node, .tag = b.tag, .payload = .{ .value_bool = true } });
    }

    fn updateSliderFromPointer(
        self: *WidgetManager,
        tree: *ui_core.UiTree,
        node_id: ui_core.UiNodeId,
        tag: []const u8,
        sl: anytype,
        idx: usize,
        mx: f32,
        my: f32,
        is_final: bool,
    ) !void {
        const rect = tree.nodes.items[idx].layout;
        const span_raw: f32 = if (sl.orientation == .horizontal) rect.width else rect.height;
        if (span_raw <= 1.0) return;
        const t = if (sl.orientation == .horizontal)
            std.math.clamp((mx - rect.x) / span_raw, 0.0, 1.0)
        else
            std.math.clamp(1.0 - (my - rect.y) / span_raw, 0.0, 1.0);
        var val = sl.range.min + (sl.range.max - sl.range.min) * @as(f64, t);
        if (sl.step > 0.0) {
            const origin = if (std.math.isFinite(sl.range.min)) sl.range.min else 0.0;
            val = origin + @round((val - origin) / sl.step) * sl.step;
        }
        val = sl.range.clamp(val);
        if (sl.auto_update) sl.value = val;
        try self.event_queue.push(.{ .node = node_id, .tag = tag, .is_final = is_final, .payload = .{ .value_f64 = val } });
    }

    fn updateScrollbarFromPointer(self: *WidgetManager, tree: *ui_core.UiTree, sb: anytype, idx: usize, mx: f32, my: f32) void {
        _ = self;
        const t_idx = tree.resolveId(sb.target_scroll) orelse return;
        const track = tree.nodes.items[idx].layout;
        const target = &tree.nodes.items[t_idx];
        if (sb.orientation == .vertical) {
            const max_sy = @max(@as(f32, 0.0), target.content_height - target.layout.height);
            if (track.height <= 1.0 or max_sy <= 0.0) return;
            const frac = std.math.clamp((my - track.y) / track.height, 0.0, 1.0);
            target.scroll_y = frac * max_sy;
        } else {
            const max_sx = @max(@as(f32, 0.0), target.content_width - target.layout.width);
            if (track.width <= 1.0 or max_sx <= 0.0) return;
            const frac = std.math.clamp((mx - track.x) / track.width, 0.0, 1.0);
            target.scroll_x = frac * max_sx;
        }
    }

    fn updateColorPlaneFromPointer(
        self: *WidgetManager,
        tree: *ui_core.UiTree,
        node_id: ui_core.UiNodeId,
        tag: []const u8,
        cp: anytype,
        idx: usize,
        mx: f32,
        my: f32,
        is_final: bool,
    ) !void {
        const rect = tree.nodes.items[idx].layout;
        if (rect.width <= 1.0 or rect.height <= 1.0) return;
        const nx = std.math.clamp((mx - rect.x) / rect.width, 0.0, 1.0);
        const ny = std.math.clamp(1.0 - (my - rect.y) / rect.height, 0.0, 1.0);
        cp.x_val = nx;
        cp.y_val = ny;
        try self.event_queue.push(.{ .node = node_id, .tag = tag, .is_final = is_final, .payload = .{ .value_vec2 = .{ nx, ny } } });
    }

    fn updateColorWheelFromPointer(
        self: *WidgetManager,
        tree: *ui_core.UiTree,
        node_id: ui_core.UiNodeId,
        tag: []const u8,
        cw: anytype,
        idx: usize,
        mx: f32,
        my: f32,
        is_final: bool,
    ) !void {
        const rect = tree.nodes.items[idx].layout;
        const sz = @min(rect.width, rect.height);
        const cx = rect.x + rect.width * 0.5;
        const cy = rect.y + rect.height * 0.5;
        const dx = mx - cx;
        const dy = my - cy;

        if (cw.drag_part == .ring) {
            var deg = std.math.atan2(dy, dx) * (180.0 / std.math.pi);
            if (deg < 0.0) deg += 360.0;
            cw.hue_deg = deg;
        } else if (cw.drag_part == .triangle) {
            const inner_r = @max(@as(f32, 2.0), sz * 0.5 - cw.ring_width);
            const tri_r = @max(@as(f32, 1.0), inner_r - 3.0);
            const hue_rad = cw.hue_deg * (std.math.pi / 180.0);
            const ah = hue_rad;
            const aw = hue_rad + (2.0 * std.math.pi / 3.0);
            const ab = hue_rad + (4.0 * std.math.pi / 3.0);
            const p_h = [2]f32{ @cos(ah) * tri_r, @sin(ah) * tri_r };
            const p_w = [2]f32{ @cos(aw) * tri_r, @sin(aw) * tri_r };
            const p_b = [2]f32{ @cos(ab) * tri_r, @sin(ab) * tri_r };

            // Barycentric coordinates in triangle (p_h, p_w, p_b)
            const denom = (p_w[1] - p_b[1]) * (p_h[0] - p_b[0]) + (p_b[0] - p_w[0]) * (p_h[1] - p_b[1]);
            if (@abs(denom) > 1e-4) {
                var u = ((p_w[1] - p_b[1]) * (dx - p_b[0]) + (p_b[0] - p_w[0]) * (dy - p_b[1])) / denom;
                var v = ((p_b[1] - p_h[1]) * (dx - p_b[0]) + (p_h[0] - p_b[0]) * (dy - p_b[1])) / denom;
                var w = 1.0 - u - v;
                u = @max(@as(f32, 0.0), u);
                v = @max(@as(f32, 0.0), v);
                w = @max(@as(f32, 0.0), w);
                const sum = u + v + w;
                if (sum > 0.0) {
                    cw.whiteness = v / sum;
                    cw.blackness = w / sum;
                }
            }
        }
        if (tree.nodes.items[idx].paint_extra == .color_wheel) {
            tree.nodes.items[idx].paint_extra.color_wheel.hue_deg = cw.hue_deg;
        }
        const col = color.hwbaToSrgba(.{ .h = cw.hue_deg, .w = cw.whiteness, .b = cw.blackness, .a = 1.0 });
        try self.event_queue.push(.{ .node = node_id, .tag = tag, .is_final = is_final, .payload = .{ .value_color = col } });
    }

    /// Widgets that arrow keys move between.
    const Group = union(enum) {
        radio: u32,
        tabs: ui_core.UiNodeId,
        menu: ui_core.UiNodeId,
        list: ui_core.UiNodeId,

        fn contains(group: Group, behavior: BehaviorKind) bool {
            return switch (group) {
                .radio => |id| behavior == .radio and behavior.radio.group_id == id,
                .tabs => |list| behavior == .tabs and behavior.tabs.list != null and std.meta.eql(behavior.tabs.list.?, list),
                .menu => |popup| switch (behavior) {
                    .menu_item => |mi| std.meta.eql(mi.popup_node, popup),
                    .menu_trigger => |mt| mt.submenu_of != null and std.meta.eql(mt.submenu_of.?, popup),
                    else => false,
                },
                .list => |box| behavior == .list_item and std.meta.eql(behavior.list_item.listbox_node, box),
            };
        }
    };

    const Move = enum { previous, next, first, last };

    fn moveKey(input: *const window.InputService, horizontal_too: bool) ?Move {
        if (input.wasKeyPressedOrRepeated(window.KeyCode.down)) return .next;
        if (input.wasKeyPressedOrRepeated(window.KeyCode.up)) return .previous;
        if (horizontal_too and input.wasKeyPressedOrRepeated(window.KeyCode.right)) return .next;
        if (horizontal_too and input.wasKeyPressedOrRepeated(window.KeyCode.left)) return .previous;
        if (input.wasKeyPressedOrRepeated(window.KeyCode.home)) return .first;
        if (input.wasKeyPressedOrRepeated(window.KeyCode.end)) return .last;
        return null;
    }

    /// Focuses the group member reached by `move` from `current` and returns it.
    fn focusInGroup(self: *WidgetManager, tree: *ui_core.UiTree, group: Group, current: ?ui_core.UiNodeId, move: Move) ?ui_core.UiNodeId {
        var first: ?ui_core.UiNodeId = null;
        var last: ?ui_core.UiNodeId = null;
        var before: ?ui_core.UiNodeId = null;
        var after: ?ui_core.UiNodeId = null;
        var seen = false;
        // Tabs that are children of their strip follow the strip order, which users may change.
        var ordered: []const usize = &.{};
        if (group == .tabs) {
            if (tree.resolveId(group.tabs)) |list| {
                for (tree.nodes.items[list].children.items) |child| {
                    const binding = self.findByNode(tree.idOf(child) orelse continue) orelse continue;
                    if (group.contains(binding.behavior)) ordered = tree.nodes.items[list].children.items;
                }
            }
        }
        const total = if (ordered.len > 0) ordered.len else self.bindings.items.len;
        for (0..total) |n| {
            const b = if (ordered.len > 0)
                (self.findByNode(tree.idOf(ordered[n]) orelse continue) orelse continue).*
            else
                self.bindings.items[n];
            if (!group.contains(b.behavior)) continue;
            const idx = tree.resolveId(b.node) orelse continue;
            if (tree.nodes.items[idx].disabled or !tree.isEffectivelyVisible(idx)) continue;
            if (first == null) first = b.node;
            if (current != null and std.meta.eql(b.node, current.?)) {
                seen = true;
            } else if (!seen) {
                before = b.node;
            } else if (after == null) {
                after = b.node;
            }
            last = b.node;
        }
        const target = switch (move) {
            .first => first,
            .last => last,
            .next => after orelse first,
            .previous => before orelse last,
        } orelse return null;
        tree.setFocus(tree.resolveId(target).?, true);
        return target;
    }

    /// Opens `popup` if needed and focuses its first or last item.
    fn enterMenu(self: *WidgetManager, tree: *ui_core.UiTree, trigger: ui_core.UiNodeId, group: u32, popup: ui_core.UiNodeId, move: Move) !void {
        const pop_b = self.findByNode(popup) orelse return;
        if (pop_b.behavior != .popover) return;
        if (!pop_b.behavior.popover.open) self.toggleMenu(tree, trigger, group, popup);
        try self.fillPopup(tree, popup);
        _ = self.focusInGroup(tree, .{ .menu = popup }, null, move);
    }

    /// `Left` inside a submenu closes it and returns to its trigger.
    fn closeSubmenu(self: *WidgetManager, tree: *ui_core.UiTree, popup: ui_core.UiNodeId) void {
        const pop_b = self.findByNode(popup) orelse return;
        if (pop_b.behavior != .popover) return;
        const anchor = self.findByNode(pop_b.behavior.popover.anchor) orelse return;
        if (anchor.behavior != .menu_trigger or anchor.behavior.menu_trigger.submenu_of == null) return;
        pop_b.behavior.popover.open = false;
        if (tree.resolveId(popup)) |pi| tree.nodes.items[pi].style.visible = false;
        if (tree.resolveId(anchor.node)) |ai| tree.setFocus(ai, true);
    }

    /// Focuses the next item of `popup` whose label starts with `letter`.
    fn typeAhead(self: *WidgetManager, tree: *ui_core.UiTree, popup: ui_core.UiNodeId, current: ui_core.UiNodeId, letter: u8) void {
        var candidate = current;
        var remaining = self.bindings.items.len;
        while (remaining > 0) : (remaining -= 1) {
            candidate = self.focusInGroup(tree, .{ .menu = popup }, candidate, .next) orelse return;
            const idx = tree.resolveId(candidate) orelse return;
            const text = tree.nodes.items[idx].text;
            if (text.len > 0 and std.ascii.toLower(text[0]) == std.ascii.toLower(letter)) return;
            if (std.meta.eql(candidate, current)) return;
        }
    }

    /// Opens the context menu of the focused node from the keyboard.
    fn openContextMenu(self: *WidgetManager, tree: *ui_core.UiTree, idx: usize) !void {
        for (self.bindings.items) |*b| {
            if (b.behavior != .popover) continue;
            const pop = &b.behavior.popover;
            const target = tree.resolveId(pop.context_target orelse continue) orelse continue;
            if (!isDescendantOrSelf(tree, idx, target)) continue;
            const r = tree.nodes.items[idx].layout;
            pop.anchor_point = .{ r.x, r.y + r.height };
            pop.open = true;
            const popup = b.node;
            if (tree.resolveId(popup)) |pi| tree.nodes.items[pi].style.visible = true;
            // Building the content can move the bindings, so `b` is not used after it.
            try self.fillPopup(tree, popup);
            _ = self.focusInGroup(tree, .{ .menu = popup }, null, .first);
            return;
        }
    }

    fn syncModalFocus(self: *WidgetManager, tree: *ui_core.UiTree) void {
        while (self.modal_depth > 0) {
            const top = self.modal_stack[self.modal_depth - 1];
            if (tree.resolveId(top.modal)) |mi| {
                if (tree.nodes.items[mi].style.visible) break;
            }
            self.modal_depth -= 1;
            if (top.prior) |prior| {
                if (tree.resolveId(prior)) |pi| {
                    if (tree.isEffectivelyVisible(pi) and !tree.nodes.items[pi].disabled) {
                        tree.setFocus(pi, true);
                        self.last_focus = prior;
                    }
                }
            }
        }
        if (tree.activeModalRoot()) |modal| {
            const id = tree.idOf(modal).?;
            var known = false;
            for (self.modal_stack[0..self.modal_depth]) |entry| {
                if (std.meta.eql(entry.modal, id)) known = true;
            }
            if (!known and self.modal_depth < self.modal_stack.len) {
                self.modal_stack[self.modal_depth] = .{ .modal = id, .prior = self.last_focus };
                self.modal_depth += 1;
            }
        }
        self.last_focus = if (tree.focused_node) |f| tree.idOf(f) else null;
    }

    fn syncRoles(self: *const WidgetManager, tree: *ui_core.UiTree) void {
        for (self.bindings.items) |b| {
            const idx = tree.resolveId(b.node) orelse continue;
            const node = &tree.nodes.items[idx];
            if (node.role != .none) continue;
            node.role = switch (b.behavior) {
                .button, .menu_trigger, .keybind_input, .number_stepper, .disclosure => .button,
                .checkbox => .checkbox,
                .radio => .radio,
                .slider, .range_slider, .color_plane, .color_wheel => .slider,
                .number_input => .spinbutton,
                .text_input => .textbox,
                .scrollbar => .scrollbar,
                .listbox => .list,
                .list_item => .list_item,
                .menu_item => .menu_item,
                .tabs => .tab,
                .popover, .tooltip, .split_handle, .move_handle, .resize_handle => .none,
            };
        }
    }

    fn onFocusedInput(
        self: *WidgetManager,
        tree: *ui_core.UiTree,
        fid: ui_core.UiNodeId,
        input: *const window.InputService,
        win_svc: ?*window.WindowService,
    ) !void {
        const idx = tree.resolveId(fid) orelse return;
        if (input.wasKeyPressed(window.KeyCode.menu) or
            (input.modifiers.shift and input.wasKeyPressed(window.KeyCode.f10)))
        {
            try self.openContextMenu(tree, idx);
            return;
        }
        const b = self.findByNode(fid) orelse return;

        switch (b.behavior) {
            .button => {
                if (activationPressed(input)) {
                    try self.event_queue.push(.{ .node = fid, .tag = b.tag, .payload = .{ .activate = {} } });
                }
            },
            .radio => |*rd| {
                if (activationPressed(input)) try self.selectRadio(tree, b, rd, idx);
                if (moveKey(input, true)) |move| {
                    if (self.focusInGroup(tree, .{ .radio = rd.group_id }, fid, move)) |target| {
                        const other = self.findByNode(target).?;
                        try self.selectRadio(tree, other, &other.behavior.radio, tree.resolveId(target).?);
                    }
                }
            },
            .menu_trigger => |mt| {
                if (mt.submenu_of) |parent_popup| {
                    if (activationPressed(input) or input.wasKeyPressed(window.KeyCode.right)) {
                        try self.enterMenu(tree, fid, 0, mt.popup_node, .first);
                    } else if (moveKey(input, false)) |move| {
                        _ = self.focusInGroup(tree, .{ .menu = parent_popup }, fid, move);
                    }
                } else if (activationPressed(input)) {
                    self.toggleMenu(tree, fid, mt.menubar_group, mt.popup_node);
                } else if (input.wasKeyPressed(window.KeyCode.down)) {
                    try self.enterMenu(tree, fid, mt.menubar_group, mt.popup_node, .first);
                } else if (input.wasKeyPressed(window.KeyCode.up)) {
                    try self.enterMenu(tree, fid, mt.menubar_group, mt.popup_node, .last);
                }
            },
            .menu_item => |mi| {
                if (activationPressed(input)) {
                    try self.chooseMenuItem(tree, b);
                } else if (moveKey(input, false)) |move| {
                    _ = self.focusInGroup(tree, .{ .menu = mi.popup_node }, fid, move);
                } else if (input.wasKeyPressed(window.KeyCode.left)) {
                    self.closeSubmenu(tree, mi.popup_node);
                } else if (input.last_text_len > 0) {
                    self.typeAhead(tree, mi.popup_node, fid, input.last_text[0]);
                }
            },
            .list_item => |li| {
                if (activationPressed(input)) try self.selectListItem(tree, li, input.modifiers);
                if (moveKey(input, false)) |move| {
                    if (self.focusInGroup(tree, .{ .list = li.listbox_node }, fid, move)) |target| {
                        const box = self.findByNode(li.listbox_node) orelse return;
                        // `Ctrl` with arrows moves through a multiple selection without changing it.
                        const only_focus = input.modifiers.ctrl and box.behavior == .listbox and box.behavior.listbox.multiple;
                        if (!only_focus) try self.selectListItem(tree, self.findByNode(target).?.behavior.list_item, input.modifiers);
                    }
                }
            },
            .tabs => |tb| {
                if (activationPressed(input)) try self.selectTab(tree, fid);
                const move: ?Move = if (input.wasKeyPressedOrRepeated(if (tb.vertical) window.KeyCode.down else window.KeyCode.right))
                    .next
                else if (input.wasKeyPressedOrRepeated(if (tb.vertical) window.KeyCode.up else window.KeyCode.left))
                    .previous
                else
                    null;
                if (move != null and tb.list != null) {
                    if (self.focusInGroup(tree, .{ .tabs = tb.list.? }, fid, move.?)) |target| try self.selectTab(tree, target);
                }
            },
            .resize_handle => |rh| {
                var dw: f32 = 0;
                var dh: f32 = 0;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.right)) dw += 16;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.left)) dw -= 16;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.down)) dh += 16;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.up)) dh -= 16;
                if (dw != 0 or dh != 0) {
                    const target = tree.resolveId(rh.target) orelse return;
                    const r = tree.nodes.items[target].layout;
                    resizeTarget(tree, rh.target, r.width + dw, r.height + dh, rh.min);
                }
            },
            .split_handle => |sh| {
                const back = if (sh.stacked) window.KeyCode.up else window.KeyCode.left;
                const forward = if (sh.stacked) window.KeyCode.down else window.KeyCode.right;
                if (input.wasKeyPressedOrRepeated(back)) try self.resizeSplit(tree, self.findByNode(fid).?, -16);
                if (input.wasKeyPressedOrRepeated(forward)) try self.resizeSplit(tree, self.findByNode(fid).?, 16);
            },
            .color_plane => |*cp| {
                const step: f32 = if (input.modifiers.shift) 0.1 else 0.02;
                var dx: f32 = 0;
                var dy: f32 = 0;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.right)) dx += step;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.left)) dx -= step;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.up)) dy += step;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.down)) dy -= step;
                if (dx != 0 or dy != 0) {
                    cp.x_val = std.math.clamp(cp.x_val + dx, 0.0, 1.0);
                    cp.y_val = std.math.clamp(cp.y_val + dy, 0.0, 1.0);
                    try self.event_queue.push(.{ .node = fid, .tag = b.tag, .is_final = true, .payload = .{ .value_vec2 = .{ cp.x_val, cp.y_val } } });
                }
            },
            .color_wheel => |*cw| {
                var turn: f32 = 0;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.right)) turn += 5;
                if (input.wasKeyPressedOrRepeated(window.KeyCode.left)) turn -= 5;
                if (turn != 0) {
                    cw.hue_deg = @mod(cw.hue_deg + turn, 360.0);
                    if (tree.nodes.items[idx].paint_extra == .color_wheel) {
                        tree.nodes.items[idx].paint_extra.color_wheel.hue_deg = cw.hue_deg;
                    }
                    const col = color.hwbaToSrgba(.{ .h = cw.hue_deg, .w = cw.whiteness, .b = cw.blackness, .a = 1.0 });
                    try self.event_queue.push(.{ .node = fid, .tag = b.tag, .is_final = true, .payload = .{ .value_color = col } });
                }
            },
            .checkbox => |*cb| {
                if (input.wasKeyPressed(window.KeyCode.enter) or input.wasKeyPressed(window.KeyCode.space)) {
                    const next = !cb.checked;
                    if (cb.auto_update) {
                        cb.checked = next;
                        tree.nodes.items[idx].checked = next;
                    }
                    try self.event_queue.push(.{ .node = fid, .tag = b.tag, .payload = .{ .value_bool = next } });
                }
            },
            .disclosure => |*dc| {
                if (moveKey(input, false)) |move| try self.focusTreeRow(tree, idx, move, input.modifiers);
                const toggle_req = input.wasKeyPressed(window.KeyCode.enter) or input.wasKeyPressed(window.KeyCode.space);
                const expand_req = input.wasKeyPressed(window.KeyCode.right) and !dc.expanded;
                const collapse_req = input.wasKeyPressed(window.KeyCode.left) and dc.expanded;
                if (toggle_req or expand_req or collapse_req) {
                    const next = if (expand_req) true else if (collapse_req) false else !dc.expanded;
                    if (dc.auto_update) {
                        dc.expanded = next;
                        tree.nodes.items[idx].expanded = next;
                        if (dc.target_body) |tb_id| {
                            if (tree.resolveId(tb_id)) |bi| tree.nodes.items[bi].style.visible = next;
                        }
                    }
                    try self.event_queue.push(.{ .node = fid, .tag = b.tag, .payload = .{ .expanded = next } });
                }
            },
            .slider => |*sl| {
                const dir: f64 = if (input.wasKeyPressedOrRepeated(window.KeyCode.right) or input.wasKeyPressedOrRepeated(window.KeyCode.up))
                    1.0
                else if (input.wasKeyPressedOrRepeated(window.KeyCode.left) or input.wasKeyPressedOrRepeated(window.KeyCode.down))
                    -1.0
                else
                    0.0;
                if (dir != 0.0) {
                    const span = @max(@as(f64, 1e-6), sl.range.max - sl.range.min);
                    const delta = if (sl.step > 0.0) sl.step else span * (if (input.modifiers.shift) @as(f64, 0.01) else @as(f64, 0.05));
                    const next = sl.range.clamp(sl.value + dir * delta);
                    if (sl.auto_update) sl.value = next;
                    try self.event_queue.push(.{ .node = fid, .tag = b.tag, .is_final = true, .payload = .{ .value_f64 = next } });
                }
            },
            .range_slider => |*rs| {
                const dir: f64 = if (input.wasKeyPressedOrRepeated(window.KeyCode.right)) 1.0 else if (input.wasKeyPressedOrRepeated(window.KeyCode.left)) -1.0 else 0.0;
                if (dir != 0.0) {
                    const span = @max(@as(f64, 1e-6), rs.range.max - rs.range.min);
                    const delta = if (rs.step > 0.0) rs.step else span * 0.05;
                    if (input.modifiers.shift) {
                        rs.max_val = @max(rs.min_val, rs.range.clamp(rs.max_val + dir * delta));
                    } else {
                        rs.min_val = @min(rs.max_val, rs.range.clamp(rs.min_val + dir * delta));
                    }
                    try self.event_queue.push(.{ .node = fid, .tag = b.tag, .is_final = true, .payload = .{ .value_vec2 = .{ @floatCast(rs.min_val), @floatCast(rs.max_val) } } });
                }
            },
            .text_input => |*ti| {
                const out = try ti.edit.processInput(tree, idx, input, win_svc, self.allocator, ti.max_len, ti.multiline);
                if (out.consumed_undo_redo) self.last_edit_consumed_undo = true;
                if (out.changed) try self.event_queue.push(.{ .node = fid, .tag = b.tag, .payload = .{ .text_changed = {} } });
                if (out.submitted) try self.event_queue.push(.{ .node = fid, .tag = b.tag, .payload = .{ .text_submit = {} } });
            },
            .keybind_input => |*kb| {
                if (kb.listening) {
                    if (input.wasKeyPressed(window.KeyCode.escape)) {
                        kb.listening = false;
                        try self.applyKeybindLabel(tree, idx, kb);
                    } else if (findFirstPressedNonModifierKey(input)) |k| {
                        kb.key = k;
                        kb.mods = input.modifiers;
                        kb.listening = false;
                        try self.applyKeybindLabel(tree, idx, kb);
                        try self.event_queue.push(.{ .node = fid, .tag = b.tag, .payload = .{ .activate = {} } });
                    }
                }
            },
            .number_input => |*ni| {
                if (ni.mode == .editing) {
                    const out = try ni.edit.processInput(tree, idx, input, win_svc, self.allocator, 64, false);
                    if (out.consumed_undo_redo) self.last_edit_consumed_undo = true;
                    if (out.submitted) {
                        try self.commitEditingNumberInput(tree, idx);
                    } else if (out.cancelled) {
                        ni.mode = .idle;
                        tree.nodes.items[idx].kind = .custom;
                        ni.edit.clearSelection(tree, idx);
                    }
                } else if (ni.mode == .idle) {
                    if (input.wasKeyPressed(window.KeyCode.enter)) {
                        beginNumberEdit(tree, idx, ni);
                        tree.setFocus(idx, true);
                        return;
                    }
                    var count: f64 = 0;
                    if (input.wasKeyPressedOrRepeated(window.KeyCode.up) or input.wasKeyPressedOrRepeated(window.KeyCode.right)) count += 1;
                    if (input.wasKeyPressedOrRepeated(window.KeyCode.down) or input.wasKeyPressedOrRepeated(window.KeyCode.left)) count -= 1;
                    if (count != 0) try self.stepNumber(self.findByNode(fid).?, if (input.modifiers.shift) count * 10 else count);
                }
            },
            else => {},
        }
    }

    fn syncListboxSelection(self: *WidgetManager, tree: *ui_core.UiTree, lb_id: ui_core.UiNodeId, selected_idx: usize) void {
        for (self.bindings.items) |b| {
            if (b.behavior == .list_item and std.meta.eql(b.behavior.list_item.listbox_node, lb_id)) {
                if (tree.resolveId(b.node)) |ni| {
                    tree.nodes.items[ni].selected = (b.behavior.list_item.index == selected_idx);
                }
            }
        }
    }

    /// Builds the content of an open popup unless it already has it.
    fn fillPopup(self: *WidgetManager, tree: *ui_core.UiTree, popup: ui_core.UiNodeId) !void {
        const pop = &(self.findByNode(popup) orelse return).behavior.popover;
        const content = pop.content orelse return;
        if (pop.content_state == .built) return;
        const idx = tree.resolveId(popup) orelse return;
        // Reopened before the old content went away: build it again, so that it is never out of date.
        tree.clearChildren(idx);
        pop.content_state = .empty;
        errdefer tree.clearChildren(idx);
        try content.build(content.context, tree, self, popup);
        self.findByNode(popup).?.behavior.popover.content_state = .built;
    }

    /// Fills the popups that opened and empties those that closed. Closed content stays for one more frame, so that the
    /// nodes named by the events of the choice that closed it are still there when the application reads them.
    fn syncPopupContent(self: *WidgetManager, tree: *ui_core.UiTree, vw: f32, vh: f32) !void {
        var filled = false;
        var i: usize = 0;
        while (i < self.bindings.items.len) : (i += 1) {
            const b = &self.bindings.items[i];
            if (b.behavior != .popover or b.behavior.popover.content == null) continue;
            const pop = &b.behavior.popover;
            if (pop.open) {
                if (pop.content_state == .built) continue;
                try self.fillPopup(tree, b.node);
                filled = true;
            } else switch (pop.content_state) {
                .empty => {},
                .built => pop.content_state = .closed,
                .closed => {
                    pop.content_state = .empty;
                    if (tree.resolveId(b.node)) |idx| tree.clearChildren(idx);
                },
            }
        }
        if (filled) tree.layoutTree(vw, vh);
    }

    fn syncPopovers(self: *WidgetManager, tree: *ui_core.UiTree, vw: f32, vh: f32) !void {
        try self.syncPopupContent(tree, vw, vh);
        for (self.bindings.items) |*b| {
            if (b.behavior != .popover) continue;
            const pop = &b.behavior.popover;
            const p_idx = tree.resolveId(b.node) orelse continue;
            const owner = &tree.nodes.items[p_idx];
            if (owner.parent == null and owner.owner == null) {
                if (tree.resolveId(pop.anchor)) |ai| tree.setOwner(p_idx, ai);
            }
            if (pop.open) {
                if (tree.resolveId(pop.anchor)) |ai| {
                    if (!tree.isEffectivelyVisible(ai)) pop.open = false;
                }
            }
            tree.nodes.items[p_idx].style.visible = pop.open;
            if (!pop.open) {
                pop.was_open = false;
                continue;
            }
            if (!pop.was_open) {
                pop.was_open = true;
                pop.restore_focus = if (tree.focused_node) |fi|
                    (if (!isDescendantOrSelf(tree, fi, p_idx)) tree.idOf(fi) else pop.anchor)
                else
                    pop.anchor;
            }

            const a_idx = tree.resolveId(pop.anchor) orelse continue;
            const anchor_r = tree.nodes.items[a_idx].layout;
            if (pop.match_anchor_width and anchor_r.width > 0.0) {
                tree.nodes.items[p_idx].style.width = anchor_r.width;
            }
            if (tree.nodes.items[p_idx].layout.width == 0.0 or tree.nodes.items[p_idx].layout.height == 0.0) {
                tree.layoutTree(vw, vh);
            }
            const pop_r = tree.nodes.items[p_idx].layout;

            var px: f32 = if (pop.anchor_point) |pt| pt[0] else anchor_r.x;
            var py: f32 = if (pop.anchor_point) |pt| pt[1] else anchor_r.y + anchor_r.height + pop.placement.gap;
            if (pop.anchor_point == null and (pop.placement.side == .right or pop.placement.side == .left)) {
                const right_x = anchor_r.x + anchor_r.width + pop.placement.gap;
                const left_x = anchor_r.x - pop_r.width - pop.placement.gap;
                const fits_right = right_x + pop_r.width + pop.window_margin <= vw;
                px = if (pop.placement.side == .right) (if (fits_right) right_x else left_x) else (if (left_x >= pop.window_margin) left_x else right_x);
                py = anchor_r.y;
            } else if (pop.anchor_point == null) {
                if (pop.placement.side == .top or (py + pop_r.height + pop.window_margin > vh and anchor_r.y - pop_r.height - pop.placement.gap >= pop.window_margin)) {
                    py = anchor_r.y - pop_r.height - pop.placement.gap;
                }
                if (pop.placement.align_mode == .end) {
                    px = anchor_r.x + anchor_r.width - pop_r.width;
                } else if (pop.placement.align_mode == .center) {
                    px = anchor_r.x + (anchor_r.width - pop_r.width) * 0.5;
                }
            }
            px = std.math.clamp(px, pop.window_margin, @max(pop.window_margin, vw - pop_r.width - pop.window_margin));
            py = std.math.clamp(py, pop.window_margin, @max(pop.window_margin, vh - pop_r.height - pop.window_margin));

            tree.nodes.items[p_idx].style.left = px;
            tree.nodes.items[p_idx].style.top = py;
        }
    }

    fn handleContextMenuOpen(self: *WidgetManager, tree: *ui_core.UiTree, hit_idx: usize, mx: f32, my: f32) void {
        for (self.bindings.items) |*b| {
            if (b.behavior != .popover) continue;
            const target = b.behavior.popover.context_target orelse continue;
            const t_idx = tree.resolveId(target) orelse continue;
            if (isDescendantOrSelf(tree, hit_idx, t_idx)) {
                b.behavior.popover.open = true;
                b.behavior.popover.anchor_point = .{ mx, my };
                if (tree.resolveId(b.node)) |pi| {
                    tree.nodes.items[pi].style.visible = true;
                }
                return;
            }
        }
    }

    fn closeMenubarGroupExcept(self: *WidgetManager, tree: *ui_core.UiTree, group: u32, keep_trigger: ui_core.UiNodeId) void {
        for (self.bindings.items) |other| {
            if (other.behavior == .menu_trigger and other.behavior.menu_trigger.menubar_group == group) {
                if (std.meta.eql(other.node, keep_trigger)) continue;
                if (self.findByNode(other.behavior.menu_trigger.popup_node)) |pop_b| {
                    if (pop_b.behavior == .popover) {
                        pop_b.behavior.popover.open = false;
                        if (tree.resolveId(other.behavior.menu_trigger.popup_node)) |pi| {
                            tree.nodes.items[pi].style.visible = false;
                        }
                    }
                }
            }
        }
    }

    fn handleMenubarHover(self: *WidgetManager, tree: *ui_core.UiTree, hit_idx: usize) void {
        const hit_id = tree.idOf(hit_idx) orelse return;
        const b = self.findByNode(hit_id) orelse return;
        if (b.behavior != .menu_trigger) return;
        const group = b.behavior.menu_trigger.menubar_group;
        if (group == 0) return;
        var any_open = false;
        for (self.bindings.items) |other| {
            if (other.behavior == .menu_trigger and other.behavior.menu_trigger.menubar_group == group) {
                if (self.findByNode(other.behavior.menu_trigger.popup_node)) |pop_b| {
                    if (pop_b.behavior == .popover and pop_b.behavior.popover.open) {
                        any_open = true;
                        break;
                    }
                }
            }
        }
        if (!any_open) return;
        self.closeMenubarGroupExcept(tree, group, b.node);
        if (self.findByNode(b.behavior.menu_trigger.popup_node)) |pop_b| {
            if (pop_b.behavior == .popover) {
                pop_b.behavior.popover.open = true;
                pop_b.behavior.popover.anchor_point = null;
                if (tree.resolveId(b.behavior.menu_trigger.popup_node)) |pi| {
                    tree.nodes.items[pi].style.visible = true;
                }
            }
        }
    }

    fn dismissTooltips(self: *WidgetManager) void {
        for (self.bindings.items) |*b| {
            if (b.behavior == .tooltip and b.behavior.tooltip.open) b.behavior.tooltip.dismissed = true;
        }
    }

    fn syncTooltips(self: *WidgetManager, tree: *ui_core.UiTree, dt_ms: f32, mouse_down: bool, vw: f32, vh: f32) void {
        for (self.bindings.items) |*b| {
            if (b.behavior != .tooltip) continue;
            const tt = &b.behavior.tooltip;
            const t_idx = tree.resolveId(tt.target_node) orelse continue;
            const p_idx = tree.resolveId(b.node) orelse continue;
            if (tree.nodes.items[p_idx].parent == null and tree.nodes.items[p_idx].owner == null) tree.setOwner(p_idx, t_idx);
            const target = &tree.nodes.items[t_idx];
            const keyboard_focus = target.focused and target.focus_visible;
            if (!target.hovered and !keyboard_focus) tt.dismissed = false;
            if ((target.hovered or keyboard_focus) and !tt.dismissed and !mouse_down and !target.disabled) {
                tt.hover_ms += dt_ms;
                if (tt.hover_ms >= tt.delay_ms) {
                    tt.open = true;
                    tree.nodes.items[p_idx].style.visible = true;
                    if (tree.nodes.items[p_idx].layout.width == 0.0 or tree.nodes.items[p_idx].layout.height == 0.0) {
                        tree.layoutTree(vw, vh);
                    }
                    const anchor_r = tree.nodes.items[t_idx].layout;
                    const pop_r = tree.nodes.items[p_idx].layout;
                    const margin: f32 = 6.0;
                    var px = anchor_r.x + (anchor_r.width - pop_r.width) * 0.5;
                    var py = anchor_r.y + anchor_r.height + 6.0;
                    if (py + pop_r.height + margin > vh and anchor_r.y - pop_r.height - 6.0 >= margin) {
                        py = anchor_r.y - pop_r.height - 6.0;
                    }
                    px = std.math.clamp(px, margin, @max(margin, vw - pop_r.width - margin));
                    py = std.math.clamp(py, margin, @max(margin, vh - pop_r.height - margin));
                    tree.nodes.items[p_idx].style.left = px;
                    tree.nodes.items[p_idx].style.top = py;
                }
            } else {
                tt.hover_ms = 0.0;
                tt.open = false;
                tree.nodes.items[p_idx].style.visible = false;
            }
        }
    }

    fn updateRangeSliderFromPointer(
        self: *WidgetManager,
        tree: *ui_core.UiTree,
        node_id: ui_core.UiNodeId,
        tag: []const u8,
        rs: anytype,
        idx: usize,
        mouse_x: f32,
        is_final: bool,
    ) !void {
        const rect = tree.nodes.items[idx].layout;
        const w = @max(@as(f32, 1.0), rect.width);
        const t = std.math.clamp((mouse_x - rect.x) / w, 0.0, 1.0);
        var val = rs.range.min + @as(f64, t) * (rs.range.max - rs.range.min);
        if (rs.step > 0.0) {
            val = @round((val - rs.range.min) / rs.step) * rs.step + rs.range.min;
        }
        val = rs.range.clamp(val);
        if (rs.auto_update) {
            switch (rs.active_thumb) {
                .min => rs.min_val = @min(val, rs.max_val),
                .max => rs.max_val = @max(val, rs.min_val),
                .none => {},
            }
        }
        try self.event_queue.push(.{
            .node = node_id,
            .tag = tag,
            .is_final = is_final,
            .payload = .{ .value_vec2 = .{ @floatCast(rs.min_val), @floatCast(rs.max_val) } },
        });
    }

    fn applyGlobalUndo(self: *WidgetManager, tree: *ui_core.UiTree) !void {
        const cmd = self.undo_history.stepUndo() orelse return;
        try self.applyUndoCommand(tree, cmd, true);
    }

    fn applyGlobalRedo(self: *WidgetManager, tree: *ui_core.UiTree) !void {
        const cmd = self.undo_history.stepRedo() orelse return;
        try self.applyUndoCommand(tree, cmd, false);
    }

    fn applyUndoCommand(self: *WidgetManager, tree: *ui_core.UiTree, cmd: text_edit.UndoCommand, is_undo: bool) !void {
        switch (cmd) {
            .widget_bool => |wb| {
                const val = if (is_undo) wb.prev else wb.next;
                if (self.findByNode(wb.node)) |b| {
                    if (b.behavior == .checkbox) {
                        b.behavior.checkbox.checked = val;
                        if (tree.resolveId(wb.node)) |idx| tree.nodes.items[idx].checked = val;
                        try self.event_queue.push(.{ .node = wb.node, .tag = b.tag, .payload = .{ .value_bool = val } });
                    }
                }
            },
            .widget_f64 => |wf| {
                const val = if (is_undo) wf.prev else wf.next;
                if (self.findByNode(wf.node)) |b| {
                    if (b.behavior == .slider) {
                        b.behavior.slider.value = val;
                        try self.event_queue.push(.{ .node = wf.node, .tag = b.tag, .is_final = true, .payload = .{ .value_f64 = val } });
                    }
                }
            },
            .widget_vec2 => |wv| {
                const val = if (is_undo) wv.prev else wv.next;
                if (self.findByNode(wv.node)) |b| {
                    if (b.behavior == .range_slider) {
                        b.behavior.range_slider.min_val = val[0];
                        b.behavior.range_slider.max_val = val[1];
                        try self.event_queue.push(.{ .node = wv.node, .tag = b.tag, .is_final = true, .payload = .{ .value_vec2 = .{ @floatCast(val[0]), @floatCast(val[1]) } } });
                    }
                }
            },
            .widget_numeric => |wn| {
                const val = if (is_undo) wn.prev else wn.next;
                if (self.findByNode(wn.node)) |b| {
                    if (b.behavior == .number_input) {
                        b.behavior.number_input.value = val;
                        try self.event_queue.push(.{ .node = wn.node, .tag = b.tag, .is_final = true, .payload = .{ .value_numeric = val } });
                    } else if (b.behavior == .slider) {
                        b.behavior.slider.value = val.asF64();
                        try self.event_queue.push(.{ .node = wn.node, .tag = b.tag, .is_final = true, .payload = .{ .value_f64 = val.asF64() } });
                    }
                }
            },
            .custom => |cc| {
                if (is_undo) cc.undo_fn(cc.ctx) else cc.redo_fn(cc.ctx);
            },
        }
    }

    fn findFirstPressedNonModifierKey(input: *const window.InputService) ?u8 {
        for (input.keys_pressed, 0..) |pressed, code| {
            if (!pressed) continue;
            // Skip SDL left/right modifier scancodes (224..231).
            if (code >= 224 and code <= 231) continue;
            return @intCast(code);
        }
        return null;
    }

    fn applyKeybindLabel(self: *WidgetManager, tree: *ui_core.UiTree, idx: usize, kb: anytype) !void {
        _ = self;
        if (kb.key == null) {
            try tree.setNodeText(idx, "Unbound");
            return;
        }
        var len: usize = 0;
        const append = struct {
            fn slice(buf: *[48]u8, cur: *usize, s: []const u8) void {
                const n = @min(s.len, buf.len - cur.*);
                @memcpy(buf[cur.* .. cur.* + n], s[0..n]);
                cur.* += n;
            }
        }.slice;
        if (kb.mods.ctrl) append(&kb.label_buf, &len, "Ctrl+");
        if (kb.mods.shift) append(&kb.label_buf, &len, "Shift+");
        if (kb.mods.alt) append(&kb.label_buf, &len, "Alt+");
        if (kb.mods.super) append(&kb.label_buf, &len, "Super+");
        const k = kb.key.?;
        var single: [1]u8 = undefined;
        const k_name: []const u8 = if (k >= 4 and k <= 29) blk: {
            single[0] = 'A' + (k - 4);
            break :blk &single;
        } else if (k >= 30 and k <= 38) blk: {
            single[0] = '1' + (k - 30);
            break :blk &single;
        } else if (k == 39) "0" else switch (k) {
            window.KeyCode.enter => "Enter",
            window.KeyCode.escape => "Esc",
            window.KeyCode.backspace => "Backspace",
            window.KeyCode.tab => "Tab",
            window.KeyCode.space => "Space",
            window.KeyCode.left => "Left",
            window.KeyCode.right => "Right",
            window.KeyCode.up => "Up",
            window.KeyCode.down => "Down",
            window.KeyCode.home => "Home",
            window.KeyCode.end => "End",
            window.KeyCode.delete => "Del",
            else => "Key",
        };
        append(&kb.label_buf, &len, k_name);
        kb.label_len = len;
        try tree.setNodeText(idx, kb.label_buf[0..len]);
    }

    fn syncScrollbars(self: *WidgetManager, tree: *ui_core.UiTree) void {
        for (self.bindings.items) |b| {
            if (b.behavior != .scrollbar) continue;
            const sb = b.behavior.scrollbar;
            const sb_idx = tree.resolveId(b.node) orelse continue;
            const tgt_idx = tree.resolveId(sb.target_scroll) orelse continue;
            const thumb_id = sb.thumb_node orelse continue;
            const thumb_idx = tree.resolveId(thumb_id) orelse continue;

            const track = tree.nodes.items[sb_idx].layout;
            const tgt = tree.nodes.items[tgt_idx];
            if (sb.orientation == .vertical) {
                const ratio = if (tgt.content_height > 0.0) @min(@as(f32, 1.0), tgt.layout.height / tgt.content_height) else 1.0;
                const thumb_h = @max(@as(f32, 16.0), track.height * ratio);
                const max_sy = @max(@as(f32, 1.0), tgt.content_height - tgt.layout.height);
                const frac = std.math.clamp(tgt.scroll_y / max_sy, 0.0, 1.0);
                tree.nodes.items[thumb_idx].style.height = thumb_h;
                tree.nodes.items[thumb_idx].style.top = frac * @max(@as(f32, 0.0), track.height - thumb_h);
            }
        }
    }
};

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    try app.resources.insert(WidgetManager, WidgetManager.init(app.allocator));
    const mgr = app.resources.get(WidgetManager).?;

    try app.services.register(.{
        .capability = "engine.ui.widgets",
        .major_version = 1,
        .provider_id = "official.ui.widgets",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = mgr,
        .api_size = @sizeOf(WidgetManager),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(WidgetManager);
}

/// Returns the `official.ui.widgets` module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.ui.widgets",
            .version = "0.2.1",
            .provides_capabilities = &.{"engine.ui.widgets/1"},
            .required_capabilities = &.{"engine.ui.tree/1"},
        },
        .build = buildModule,
        .stop = stopModule,
    };
}
