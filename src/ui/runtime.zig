//! Unified UI runtime coordinating tree, events, behaviors, bindings, transitions, router, and toasts.

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core.zig");

/// Backend-neutral draw command list emitted by `UiRuntime.paint`.
pub const DrawCmdList = std.ArrayList(graphics.DrawCommand);

/// Unified runtime owning all core UI subsystems and stepping them in deterministic order.
pub const UiRuntime = struct {
    /// Retained UI node tree.
    tree: ui_core.UiTree,
    /// Capture/target/bubble event router.
    events: ui_core.event_router.EventRouter,
    /// Custom component and behavior host.
    behaviors: ui_core.behavior.BehaviorHost,
    /// Change-driven typed data binding store.
    bindings: ui_core.binding.BindingStore,
    /// Eased UI property transition manager.
    transitions: ui_core.transitions.TransitionManager,
    /// Stack-based screen router.
    router: ui_core.router.UiRouter,
    /// Auto-expiring notification toast queue.
    toasts: ui_core.router.ToastQueue,
    /// Scoped component template registry.
    components: ui_core.template.ComponentRegistry,
    /// Active drag-and-drop transaction state.
    drag_drop: ui_core.drag_drop.DragDropState = .{},
    /// Node that received a valid, non-prevented `.pointer_down` for the active press sequence.
    pressed_pointer_target: ?ui_core.UiNodeId = null,
    /// Pointer button index associated with `pressed_pointer_target`.
    pressed_pointer_button: u8 = 0,

    /// Granular per-device input consumption flags returned by `UiRuntime.stepWithInputDetailed`.
    pub const UiInputConsumption = struct {
        pointer: bool = false,
        wheel: bool = false,
        keyboard: bool = false,
        text: bool = false,
        gamepad: bool = false,
    };

    /// Backend-neutral input snapshot consumed by `UiRuntime.stepWithInput`.
    pub const UiInputSnapshot = struct {
        mouse_x: f32 = 0,
        mouse_y: f32 = 0,
        left_down: bool = false,
        left_clicked: bool = false,
        left_released: bool = false,
        right_down: bool = false,
        right_clicked: bool = false,
        right_released: bool = false,
        middle_down: bool = false,
        middle_clicked: bool = false,
        middle_released: bool = false,
        wheel_dx: f32 = 0,
        wheel_dy: f32 = 0,
        key_down_code: u16 = 0,
        /// True when `key_down_code` is the auto-repeat of a held key.
        key_repeat: bool = false,
        key_up_code: u16 = 0,
        tab_pressed: bool = false,
        escape_pressed: bool = false,
        shift: bool = false,
        ctrl: bool = false,
        alt: bool = false,
        /// Bitmask of active modifiers (bit 0 = shift, bit 1 = ctrl, bit 2 = alt).
        modifiers: u8 = 0,
        text: []const u8 = "",
        timestamp_s: f64 = 0,
    };

    /// Callback invoked after `EventRouter` and `BehaviorHost` when `ev.default_prevented` is false.
    pub const WidgetDispatchFn = *const fn (
        ctx: ?*anyopaque,
        tree: *ui_core.UiTree,
        target_idx: usize,
        ev: *ui_core.event_router.UiEvent,
        user_data: ?*anyopaque,
    ) bool;

    /// Initializes all UI subsystems using `allocator`.
    pub fn init(allocator: std.mem.Allocator) UiRuntime {
        return .{
            .tree = ui_core.UiTree.init(allocator),
            .events = ui_core.event_router.EventRouter.init(allocator),
            .behaviors = ui_core.behavior.BehaviorHost.init(allocator),
            .bindings = ui_core.binding.BindingStore.init(allocator),
            .transitions = ui_core.transitions.TransitionManager.init(allocator),
            .router = ui_core.router.UiRouter.init(allocator),
            .toasts = ui_core.router.ToastQueue.init(allocator),
            .components = ui_core.template.ComponentRegistry.init(allocator),
            .drag_drop = .{},
        };
    }

    /// Releases all resources owned by the UI runtime subsystems.
    pub fn deinit(self: *UiRuntime) void {
        self.components.deinit(&self.tree);
        self.tree.hook_ctx = null;
        self.tree.measure_hook = null;
        self.tree.arrange_hook = null;
        self.tree.paint_hook = null;
        self.tree.destroy_hook = null;
        self.toasts.deinit();
        self.router.deinit();
        self.transitions.deinit();
        self.bindings.deinit();
        self.behaviors.deinit();
        self.events.deinit();
        self.tree.deinit();
    }

    /// Binds `UiTree` lifecycle, layout, and paint hooks to this `UiRuntime` instance.
    ///
    /// Safe to call repeatedly; only updates hooks when `self.tree.hook_ctx` does not
    /// already point to `self` (for example after returning `UiRuntime` by value from `init`).
    pub fn bindTreeHooks(self: *UiRuntime) void {
        if (self.tree.hook_ctx != @as(?*anyopaque, self)) {
            self.tree.hook_ctx = self;
            self.tree.measure_hook = onMeasureHook;
            self.tree.arrange_hook = onArrangeHook;
            self.tree.paint_hook = onPaintHook;
            self.tree.destroy_hook = onDestroyHook;
        }
    }

    fn onMeasureHook(
        ctx: ?*anyopaque,
        tree: *const ui_core.UiTree,
        node_id: ui_core.UiNodeId,
        avail_w: f32,
        avail_h: f32,
    ) ?ui_core.behavior.MeasureResult {
        const self: *UiRuntime = @ptrCast(@alignCast(ctx orelse return null));
        return self.behaviors.measureNode(tree, node_id, avail_w, avail_h);
    }

    fn onArrangeHook(
        ctx: ?*anyopaque,
        tree: *ui_core.UiTree,
        node_id: ui_core.UiNodeId,
        rect: ui_core.UiRect,
    ) void {
        const self: *UiRuntime = @ptrCast(@alignCast(ctx orelse return));
        self.behaviors.arrangeNode(tree, node_id, rect);
    }

    fn onPaintHook(
        ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        tree: *const ui_core.UiTree,
        node_id: ui_core.UiNodeId,
        rect: ui_core.UiRect,
        out_cmds: *std.ArrayList(graphics.DrawCommand),
    ) anyerror!bool {
        const self: *UiRuntime = @ptrCast(@alignCast(ctx orelse return false));
        try self.behaviors.paintNode(tree, node_id, rect, out_cmds, allocator);
        return false;
    }

    fn onDestroyHook(ctx: ?*anyopaque, node_id: ui_core.UiNodeId) void {
        const self: *UiRuntime = @ptrCast(@alignCast(ctx orelse return));
        self.components.onDestroyNode(&self.tree, node_id);
        _ = self.behaviors.detach(node_id);
        self.events.offNode(node_id);
        self.bindings.unsubscribeNode(node_id);
        self.transitions.cancel(node_id);
        if (self.pressed_pointer_target) |pt| {
            if (pt == node_id) {
                self.pressed_pointer_target = null;
                self.pressed_pointer_button = 0;
            }
        }
        if (self.drag_drop.active) {
            if (self.drag_drop.source_node) |src| {
                if (src == node_id) self.drag_drop.cancelDrag();
            }
            if (self.drag_drop.hover_target) |tgt| {
                if (tgt == node_id) self.drag_drop.hover_target = null;
            }
        }
    }

    fn dispatchToNode(
        self: *UiRuntime,
        target_idx: usize,
        ev: *ui_core.event_router.UiEvent,
        widgets: ?*anyopaque,
        widget_dispatch_fn: ?WidgetDispatchFn,
        widget_user_data: ?*anyopaque,
    ) !void {
        const target_id = self.tree.idOf(target_idx) orelse return;
        const init_local = self.tree.screenToLocal(target_idx, ev.pointer_x, ev.pointer_y);
        ev.phase = .target;
        ev.target = target_id;
        ev.current_target = target_id;
        ev.local_x = init_local.x;
        ev.local_y = init_local.y;

        try self.events.dispatch(&self.tree, target_idx, ev);

        // Re-resolve in case a listener destroyed or moved the target node, and restore target-phase metadata.
        const resolved_idx = self.tree.resolveId(target_id) orelse return;
        const resolved_local = self.tree.screenToLocal(resolved_idx, ev.pointer_x, ev.pointer_y);
        ev.phase = .target;
        ev.current_target = target_id;
        ev.local_x = resolved_local.x;
        ev.local_y = resolved_local.y;

        if (self.behaviors.dispatchEvent(&self.tree, target_id, ev)) {
            ev.preventDefault();
        }
        if (!ev.default_prevented) {
            if (widget_dispatch_fn) |wfn| {
                const w_idx = self.tree.resolveId(target_id) orelse return;
                _ = wfn(widgets, &self.tree, w_idx, ev, widget_user_data);
            }
        }
    }

    fn clearPointerCapture(self: *UiRuntime) void {
        if (self.tree.pressed_node) |p| {
            if (p < self.tree.nodes.items.len) self.tree.nodes.items[p].pressed = false;
        }
        self.tree.pressed_node = null;
        self.tree.pointer_capture_node = null;
    }

    fn computeConsumption(
        self: *const UiRuntime,
        pointer_interacted: bool,
        wheel_interacted: bool,
        keyboard_interacted: bool,
        text_interacted: bool,
        gamepad_interacted: bool,
    ) UiInputConsumption {
        var c = UiInputConsumption{
            .pointer = pointer_interacted,
            .wheel = wheel_interacted,
            .keyboard = keyboard_interacted,
            .text = text_interacted,
            .gamepad = gamepad_interacted,
        };
        if (self.tree.pointer_capture_node) |pc_idx| {
            if (pc_idx < self.tree.nodes.items.len and self.tree.nodes.items[pc_idx].alive) {
                c.pointer = true;
            }
        }
        if (self.pressed_pointer_target != null) {
            c.pointer = true;
        }
        if (self.tree.focused_node) |f_idx| {
            if (f_idx < self.tree.nodes.items.len and self.tree.nodes.items[f_idx].alive and self.tree.nodes.items[f_idx].kind == .textbox) {
                c.keyboard = true;
                c.text = true;
            }
        }
        for (self.tree.roots.items) |r_idx| {
            const r = &self.tree.nodes.items[r_idx];
            if (r.alive and r.style.visible and r.style.layer == .modal) {
                c.pointer = true;
                c.wheel = true;
                c.keyboard = true;
                c.text = true;
                c.gamepad = true;
                break;
            }
        }
        return c;
    }

    /// Processes an optional `UiInputSnapshot` through `EventRouter`, `BehaviorHost`, and an
    /// optional default widget dispatcher (skipped when `ev.preventDefault()` is called),
    /// then steps runtime subsystems and layout. Returns `true` if UI consumed input.
    pub fn stepWithInput(
        self: *UiRuntime,
        input: ?UiInputSnapshot,
        widgets: ?*anyopaque,
        widget_dispatch_fn: ?WidgetDispatchFn,
        widget_user_data: ?*anyopaque,
        dt_s: f32,
        viewport_w: f32,
        viewport_h: f32,
        dpi_scale: f32,
    ) !bool {
        const c = try self.stepWithInputDetailed(input, widgets, widget_dispatch_fn, widget_user_data, dt_s, viewport_w, viewport_h, dpi_scale);
        return c.pointer or c.wheel or c.keyboard or c.text or c.gamepad;
    }

    /// Processes an optional `UiInputSnapshot` in canonical frame order (layout-if-dirty ->
    /// hit-test & hover -> event dispatch & capture -> behaviors/transitions/toasts -> layout-if-dirty)
    /// and returns granular per-device consumption flags.
    pub fn stepWithInputDetailed(
        self: *UiRuntime,
        input: ?UiInputSnapshot,
        widgets: ?*anyopaque,
        widget_dispatch_fn: ?WidgetDispatchFn,
        widget_user_data: ?*anyopaque,
        dt_s: f32,
        viewport_w: f32,
        viewport_h: f32,
        dpi_scale: f32,
    ) !UiInputConsumption {
        self.bindTreeHooks();

        const inp = input orelse {
            self.step(dt_s, dt_s, viewport_w, viewport_h, dpi_scale);
            return self.computeConsumption(false, false, false, false, false);
        };

        self.tree.frame_dt_s = dt_s;
        // Canonical order: resolve pending layout changes before hit-testing and event dispatch.
        self.tree.setViewport(viewport_w, viewport_h, dpi_scale);
        self.tree.layoutIfDirty(viewport_w, viewport_h);

        if (self.tree.focused_node != null) {
            self.tree.caret_phase = @mod(self.tree.caret_phase + self.tree.frame_dt_s, 1.0);
        }

        const prev_hovered_id = if (self.tree.hovered_node) |idx| self.tree.idOf(idx) else null;
        if (self.tree.hovered_node) |prev_h| {
            if (prev_h < self.tree.nodes.items.len) self.tree.nodes.items[prev_h].hovered = false;
        }
        const hit_opt = self.tree.hitTest(inp.mouse_x, inp.mouse_y);
        const hit_id = if (hit_opt) |idx| self.tree.idOf(idx) else null;
        if (hit_opt) |h| {
            if (!self.tree.nodes.items[h].disabled) {
                self.tree.nodes.items[h].hovered = true;
                self.tree.hovered_node = h;
            } else {
                self.tree.hovered_node = null;
            }
        } else {
            self.tree.hovered_node = null;
        }
        const new_hovered_id = if (self.tree.hovered_node) |idx| self.tree.idOf(idx) else null;

        const ptr_target_opt = self.tree.pointer_capture_node orelse hit_opt;
        const ptr_target_id = if (ptr_target_opt) |idx| self.tree.idOf(idx) else null;

        if (prev_hovered_id != new_hovered_id) {
            if (prev_hovered_id) |leave_id| {
                if (self.tree.resolveId(leave_id)) |leave_idx| {
                    var leave_ev = ui_core.event_router.UiEvent{
                        .kind = .pointer_leave,
                        .target = .{ .index = 0, .generation = 0 },
                        .current_target = .{ .index = 0, .generation = 0 },
                        .pointer_x = inp.mouse_x,
                        .pointer_y = inp.mouse_y,
                        .modifiers = inp.modifiers,
                        .timestamp_s = inp.timestamp_s,
                    };
                    try self.dispatchToNode(leave_idx, &leave_ev, widgets, widget_dispatch_fn, widget_user_data);
                }
            }
            if (new_hovered_id) |enter_id| {
                if (self.tree.resolveId(enter_id)) |enter_idx| {
                    var enter_ev = ui_core.event_router.UiEvent{
                        .kind = .pointer_enter,
                        .target = .{ .index = 0, .generation = 0 },
                        .current_target = .{ .index = 0, .generation = 0 },
                        .pointer_x = inp.mouse_x,
                        .pointer_y = inp.mouse_y,
                        .modifiers = inp.modifiers,
                        .timestamp_s = inp.timestamp_s,
                    };
                    try self.dispatchToNode(enter_idx, &enter_ev, widgets, widget_dispatch_fn, widget_user_data);
                }
            }
        }

        var pointer_interacted = false;
        if (ptr_target_id) |tid| {
            if (self.tree.resolveId(tid)) |t_idx| {
                var move_ev = ui_core.event_router.UiEvent{
                    .kind = .pointer_move,
                    .target = .{ .index = 0, .generation = 0 },
                    .current_target = .{ .index = 0, .generation = 0 },
                    .pointer_x = inp.mouse_x,
                    .pointer_y = inp.mouse_y,
                    .modifiers = inp.modifiers,
                    .timestamp_s = inp.timestamp_s,
                };
                try self.dispatchToNode(t_idx, &move_ev, widgets, widget_dispatch_fn, widget_user_data);

                if (inp.left_down and self.tree.pointer_capture_node != null) {
                    pointer_interacted = true;
                }

                if (inp.left_clicked) {
                    pointer_interacted = true;
                    if (self.tree.resolveId(tid)) |cur_idx| {
                        var ev = ui_core.event_router.UiEvent{
                            .kind = .pointer_down,
                            .target = .{ .index = 0, .generation = 0 },
                            .current_target = .{ .index = 0, .generation = 0 },
                            .pointer_x = inp.mouse_x,
                            .pointer_y = inp.mouse_y,
                            .button = 0,
                            .modifiers = inp.modifiers,
                            .timestamp_s = inp.timestamp_s,
                        };
                        try self.dispatchToNode(cur_idx, &ev, widgets, widget_dispatch_fn, widget_user_data);
                        if (!ev.default_prevented) {
                            if (self.tree.resolveId(tid)) |cap_idx| {
                                if (!self.tree.nodes.items[cap_idx].disabled) {
                                    self.tree.focus_visible = false;
                                    self.tree.pressed_node = cap_idx;
                                    self.tree.pointer_capture_node = cap_idx;
                                    self.tree.nodes.items[cap_idx].pressed = true;
                                }
                                self.pressed_pointer_target = tid;
                                self.pressed_pointer_button = 0;
                            }
                        }
                    }
                }
                if (inp.left_released) {
                    pointer_interacted = true;
                    const pressed_tid = self.pressed_pointer_target;
                    const pressed_btn = self.pressed_pointer_button;
                    self.pressed_pointer_target = null;
                    self.pressed_pointer_button = 0;
                    self.clearPointerCapture();

                    if (self.tree.resolveId(tid)) |cur_idx| {
                        var ev = ui_core.event_router.UiEvent{
                            .kind = .pointer_up,
                            .target = .{ .index = 0, .generation = 0 },
                            .current_target = .{ .index = 0, .generation = 0 },
                            .pointer_x = inp.mouse_x,
                            .pointer_y = inp.mouse_y,
                            .button = 0,
                            .modifiers = inp.modifiers,
                            .timestamp_s = inp.timestamp_s,
                        };
                        try self.dispatchToNode(cur_idx, &ev, widgets, widget_dispatch_fn, widget_user_data);

                        if (pressed_tid != null and pressed_btn == 0 and pressed_tid.? == tid and hit_id != null and hit_id.? == tid) {
                            if (self.tree.resolveId(tid)) |click_idx| {
                                var click_ev = ui_core.event_router.UiEvent{
                                    .kind = .click,
                                    .target = .{ .index = 0, .generation = 0 },
                                    .current_target = .{ .index = 0, .generation = 0 },
                                    .pointer_x = inp.mouse_x,
                                    .pointer_y = inp.mouse_y,
                                    .button = 0,
                                    .modifiers = inp.modifiers,
                                    .timestamp_s = inp.timestamp_s,
                                };
                                try self.dispatchToNode(click_idx, &click_ev, widgets, widget_dispatch_fn, widget_user_data);
                            }
                        }
                    }
                }
                if (inp.right_clicked) {
                    pointer_interacted = true;
                    if (self.tree.resolveId(tid)) |cur_idx| {
                        var ev = ui_core.event_router.UiEvent{
                            .kind = .pointer_down,
                            .target = .{ .index = 0, .generation = 0 },
                            .current_target = .{ .index = 0, .generation = 0 },
                            .pointer_x = inp.mouse_x,
                            .pointer_y = inp.mouse_y,
                            .button = 1,
                            .modifiers = inp.modifiers,
                            .timestamp_s = inp.timestamp_s,
                        };
                        try self.dispatchToNode(cur_idx, &ev, widgets, widget_dispatch_fn, widget_user_data);
                    }
                }
                if (inp.right_released) {
                    pointer_interacted = true;
                    if (self.tree.resolveId(tid)) |cur_idx| {
                        var ev = ui_core.event_router.UiEvent{
                            .kind = .pointer_up,
                            .target = .{ .index = 0, .generation = 0 },
                            .current_target = .{ .index = 0, .generation = 0 },
                            .pointer_x = inp.mouse_x,
                            .pointer_y = inp.mouse_y,
                            .button = 1,
                            .modifiers = inp.modifiers,
                            .timestamp_s = inp.timestamp_s,
                        };
                        try self.dispatchToNode(cur_idx, &ev, widgets, widget_dispatch_fn, widget_user_data);
                    }
                }
                if (inp.middle_clicked) {
                    pointer_interacted = true;
                    if (self.tree.resolveId(tid)) |cur_idx| {
                        var ev = ui_core.event_router.UiEvent{
                            .kind = .pointer_down,
                            .target = .{ .index = 0, .generation = 0 },
                            .current_target = .{ .index = 0, .generation = 0 },
                            .pointer_x = inp.mouse_x,
                            .pointer_y = inp.mouse_y,
                            .button = 2,
                            .modifiers = inp.modifiers,
                            .timestamp_s = inp.timestamp_s,
                        };
                        try self.dispatchToNode(cur_idx, &ev, widgets, widget_dispatch_fn, widget_user_data);
                    }
                }
                if (inp.middle_released) {
                    pointer_interacted = true;
                    if (self.tree.resolveId(tid)) |cur_idx| {
                        var ev = ui_core.event_router.UiEvent{
                            .kind = .pointer_up,
                            .target = .{ .index = 0, .generation = 0 },
                            .current_target = .{ .index = 0, .generation = 0 },
                            .pointer_x = inp.mouse_x,
                            .pointer_y = inp.mouse_y,
                            .button = 2,
                            .modifiers = inp.modifiers,
                            .timestamp_s = inp.timestamp_s,
                        };
                        try self.dispatchToNode(cur_idx, &ev, widgets, widget_dispatch_fn, widget_user_data);
                    }
                }
            }
        }
        if ((inp.left_released or !inp.left_down) and !inp.left_clicked) {
            self.pressed_pointer_target = null;
            self.pressed_pointer_button = 0;
            self.clearPointerCapture();
        }

        var wheel_interacted = false;
        if (@abs(inp.wheel_dy) > 0.001 or @abs(inp.wheel_dx) > 0.001) {
            if (hit_id orelse ptr_target_id) |wid| {
                if (self.tree.resolveId(wid)) |w_idx| {
                    wheel_interacted = true;
                    var wheel_ev = ui_core.event_router.UiEvent{
                        .kind = .wheel,
                        .target = .{ .index = 0, .generation = 0 },
                        .current_target = .{ .index = 0, .generation = 0 },
                        .pointer_x = inp.mouse_x,
                        .pointer_y = inp.mouse_y,
                        .wheel_dx = inp.wheel_dx,
                        .wheel_dy = inp.wheel_dy,
                        .modifiers = inp.modifiers,
                        .timestamp_s = inp.timestamp_s,
                    };
                    try self.dispatchToNode(w_idx, &wheel_ev, widgets, widget_dispatch_fn, widget_user_data);
                    if (!wheel_ev.default_prevented and @abs(inp.wheel_dy) > 0.001) {
                        _ = self.tree.handleScroll(inp.mouse_x, inp.mouse_y, inp.wheel_dy);
                    }
                }
            }
        }

        var keyboard_interacted = false;
        var text_interacted = false;
        var key_target_opt = self.tree.focused_node;
        if (inp.tab_pressed) {
            var tab_prevented = false;
            if (key_target_opt) |k_idx| {
                keyboard_interacted = true;
                var tab_ev = ui_core.event_router.UiEvent{
                    .kind = .key_down,
                    .target = .{ .index = 0, .generation = 0 },
                    .current_target = .{ .index = 0, .generation = 0 },
                    .key_code = '\t',
                    .modifiers = inp.modifiers,
                    .timestamp_s = inp.timestamp_s,
                };
                try self.dispatchToNode(k_idx, &tab_ev, widgets, widget_dispatch_fn, widget_user_data);
                tab_prevented = tab_ev.default_prevented;
            }
            if (!tab_prevented) {
                if (self.tree.focusNext(inp.shift) != null) {
                    keyboard_interacted = true;
                }
            }
            key_target_opt = self.tree.focused_node;
        }

        if (inp.escape_pressed) {
            if (key_target_opt) |k_idx| {
                keyboard_interacted = true;
                var esc_ev = ui_core.event_router.UiEvent{
                    .kind = .cancel,
                    .target = .{ .index = 0, .generation = 0 },
                    .current_target = .{ .index = 0, .generation = 0 },
                    .key_code = 27,
                    .modifiers = inp.modifiers,
                    .timestamp_s = inp.timestamp_s,
                };
                try self.dispatchToNode(k_idx, &esc_ev, widgets, widget_dispatch_fn, widget_user_data);
            }
        }

        if (inp.key_down_code != 0) {
            if (key_target_opt) |k_idx| {
                keyboard_interacted = true;
                var kd_ev = ui_core.event_router.UiEvent{
                    .kind = .key_down,
                    .target = .{ .index = 0, .generation = 0 },
                    .current_target = .{ .index = 0, .generation = 0 },
                    .key_code = inp.key_down_code,
                    .key_repeat = inp.key_repeat,
                    .modifiers = inp.modifiers,
                    .timestamp_s = inp.timestamp_s,
                };
                try self.dispatchToNode(k_idx, &kd_ev, widgets, widget_dispatch_fn, widget_user_data);
            }
        }

        if (inp.key_up_code != 0) {
            if (key_target_opt) |k_idx| {
                keyboard_interacted = true;
                var ku_ev = ui_core.event_router.UiEvent{
                    .kind = .key_up,
                    .target = .{ .index = 0, .generation = 0 },
                    .current_target = .{ .index = 0, .generation = 0 },
                    .key_code = inp.key_up_code,
                    .modifiers = inp.modifiers,
                    .timestamp_s = inp.timestamp_s,
                };
                try self.dispatchToNode(k_idx, &ku_ev, widgets, widget_dispatch_fn, widget_user_data);
            }
        }

        if (inp.text.len > 0) {
            if (key_target_opt) |k_idx| {
                text_interacted = true;
                var txt_ev = ui_core.event_router.UiEvent{
                    .kind = .text_input,
                    .target = .{ .index = 0, .generation = 0 },
                    .current_target = .{ .index = 0, .generation = 0 },
                    .text = inp.text,
                    .modifiers = inp.modifiers,
                    .timestamp_s = inp.timestamp_s,
                };
                try self.dispatchToNode(k_idx, &txt_ev, widgets, widget_dispatch_fn, widget_user_data);
            }
        }

        self.step(dt_s, dt_s, viewport_w, viewport_h, dpi_scale);
        return self.computeConsumption(pointer_interacted, wheel_interacted, keyboard_interacted, text_interacted, false);
    }

    /// Advances behaviors, transitions, and toasts, then updates viewport and layout if dirty.
    pub fn step(
        self: *UiRuntime,
        realtime_dt: f32,
        game_dt: f32,
        viewport_w: f32,
        viewport_h: f32,
        dpi_scale: f32,
    ) void {
        self.bindTreeHooks();
        self.behaviors.updateAll(&self.tree, game_dt);
        self.drag_drop.validateAlive(&self.tree);
        self.transitions.stepWithClocks(&self.tree, realtime_dt, game_dt);
        self.toasts.step(realtime_dt);
        self.tree.setViewport(viewport_w, viewport_h, dpi_scale);
        self.tree.layoutIfDirty(viewport_w, viewport_h);
    }

    /// Emits backend-neutral draw commands for the current UI tree into `out_cmds`.
    pub fn paint(
        self: *UiRuntime,
        frame_allocator: std.mem.Allocator,
        out_cmds: *std.ArrayList(graphics.DrawCommand),
    ) !void {
        self.bindTreeHooks();
        try self.tree.paint(frame_allocator, out_cmds);
    }

    /// Destroys a single node (and any descendants) while atomically cleaning up
    /// attached behaviors, event listeners, binding subscriptions, and transitions.
    pub fn destroyNode(self: *UiRuntime, idx: usize) void {
        self.destroySubtree(idx);
    }

    /// Destroys the subtree rooted at `idx` and cleans up all runtime subsystem state
    /// (behaviors, event listeners, binding subscriptions, and transitions) for every
    /// node in the subtree before removing it from `tree`.
    pub fn destroySubtree(self: *UiRuntime, idx: usize) void {
        self.bindTreeHooks();
        if (idx >= self.tree.nodes.items.len) return;
        if (!self.tree.nodes.items[idx].alive) return;
        self.tree.removeSubtree(idx);
    }
};
