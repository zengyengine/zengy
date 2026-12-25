//! Ordered UI event routing with capture, target, and bubble phases.

const std = @import("std");
const ui_core = @import("ui_core.zig");

/// Propagation phase of a `UiEvent` during dispatch.
pub const EventPhase = enum {
    /// Traveling from the root ancestor down toward the target's parent.
    capture,
    /// Executing on the target node itself.
    target,
    /// Traveling from the target's parent back up toward the root ancestor.
    bubble,
};

/// Semantic kinds of UI events routed through `EventRouter`.
pub const UiEventKind = enum {
    pointer_down,
    pointer_up,
    pointer_move,
    pointer_enter,
    pointer_leave,
    click,
    wheel,
    key_down,
    key_up,
    text_input,
    focus_gained,
    focus_lost,
    activate,
    cancel,
    custom,
};

/// Mutable event payload passed to registered `EventListenerFn` callbacks.
pub const UiEvent = struct {
    /// Semantic kind of this event.
    kind: UiEventKind,
    /// Current propagation phase.
    phase: EventPhase = .target,
    /// Generational ID of the original target node.
    target: ui_core.UiNodeId,
    /// Generational ID of the node whose listeners are currently executing.
    current_target: ui_core.UiNodeId,
    /// Pointer X coordinate in world/logical UI space, if applicable.
    pointer_x: f32 = 0,
    /// Pointer Y coordinate in world/logical UI space, if applicable.
    pointer_y: f32 = 0,
    /// Pointer X coordinate in local `current_target` node space, if applicable.
    local_x: f32 = 0,
    /// Pointer Y coordinate in local `current_target` node space, if applicable.
    local_y: f32 = 0,
    /// Pointer button index (0 = primary, 1 = secondary, 2 = middle).
    button: u8 = 0,
    /// Pointer identifier for multi-pointer or touch interactions.
    pointer_id: u32 = 0,
    /// Horizontal scroll wheel delta.
    wheel_dx: f32 = 0,
    /// Vertical scroll wheel delta.
    wheel_dy: f32 = 0,
    /// Platform-neutral key code for key events.
    key_code: u16 = 0,
    /// True when a `.key_down` comes from the keyboard's auto-repeat of a held key, not from a new press.
    key_repeat: bool = false,
    /// Bitmask of active modifier keys.
    modifiers: u8 = 0,
    /// UTF-8 text payload for `.text_input` events.
    text: []const u8 = "",
    /// Click multiplicity (1 = single, 2 = double, ...).
    click_count: u8 = 1,
    /// Event timestamp in seconds.
    timestamp_s: f64 = 0,
    /// True when pointer capture was lost for this interaction.
    pointer_capture_lost: bool = false,
    /// When true, halts further propagation across remaining phases and nodes.
    stop_propagation: bool = false,
    /// When true, signals that default handling should be suppressed.
    default_prevented: bool = false,
    /// Application-defined tag for `.custom` events.
    custom_tag: u64 = 0,

    /// Stops further propagation of this event to subsequent nodes and phases.
    pub fn stopPropagation(self: *UiEvent) void {
        self.stop_propagation = true;
    }

    /// Marks this event as having its default action prevented.
    pub fn preventDefault(self: *UiEvent) void {
        self.default_prevented = true;
    }
};

/// Callback signature for UI event listeners. The router snapshots registrations
/// during dispatch, so callers must keep `ctx` alive until that dispatch returns,
/// even if the listener is removed with `offNode` in the meantime. Destroying the
/// listener's node prevents later callbacks in the snapshot from running.
pub const EventListenerFn = *const fn (ctx: ?*anyopaque, event: *UiEvent) void;

/// Stored listener registration entry.
const ListenerEntry = struct {
    node_id: ui_core.UiNodeId,
    kind: UiEventKind,
    capture: bool,
    listener: EventListenerFn,
    ctx: ?*anyopaque,
};

/// Dispatches `UiEvent` instances through a `UiTree` in capture -> target -> bubble order.
pub const EventRouter = struct {
    allocator: std.mem.Allocator,
    listeners: std.ArrayList(ListenerEntry) = .empty,

    /// Initializes an empty `EventRouter`.
    pub fn init(allocator: std.mem.Allocator) EventRouter {
        return .{ .allocator = allocator };
    }

    /// Releases all listener storage owned by this router.
    pub fn deinit(self: *EventRouter) void {
        self.listeners.deinit(self.allocator);
    }

    /// Registers a listener for `(node_id, kind)` in either capture (`capture = true`) or target/bubble (`capture = false`) phase.
    pub fn on(
        self: *EventRouter,
        node_id: ui_core.UiNodeId,
        kind: UiEventKind,
        capture: bool,
        listener: EventListenerFn,
        ctx: ?*anyopaque,
    ) !void {
        try self.listeners.append(self.allocator, .{
            .node_id = node_id,
            .kind = kind,
            .capture = capture,
            .listener = listener,
            .ctx = ctx,
        });
    }

    /// Removes all listeners registered for `node_id`.
    pub fn offNode(self: *EventRouter, node_id: ui_core.UiNodeId) void {
        var i: usize = 0;
        while (i < self.listeners.items.len) {
            if (self.listeners.items[i].node_id == node_id) {
                _ = self.listeners.orderedRemove(i);
            } else {
                i += 1;
            }
        }
    }

    /// Dispatches `event` to `target_idx` in `tree` following capture (root -> parent) -> target -> bubble (parent -> root) order.
    pub fn dispatch(
        self: *const EventRouter,
        tree: *const ui_core.UiTree,
        target_idx: usize,
        event: *UiEvent,
    ) !void {
        if (event.stop_propagation) return;
        const target_id = tree.idOf(target_idx) orelse return;
        const target_node = tree.nodes.items[target_idx];

        var ancestors: std.ArrayList(ui_core.UiNodeId) = .empty;
        defer ancestors.deinit(self.allocator);

        var cur_parent = target_node.parent;
        while (cur_parent) |p_idx| {
            if (p_idx >= tree.nodes.items.len) break;
            const p_node = tree.nodes.items[p_idx];
            const p_id = tree.idOf(p_idx) orelse break;
            try ancestors.append(self.allocator, p_id);
            cur_parent = p_node.parent;
        }

        var snapshot: std.ArrayList(ListenerEntry) = .empty;
        defer snapshot.deinit(self.allocator);

        // 1. Capture phase: root -> parent
        var i: usize = ancestors.items.len;
        while (i > 0) {
            i -= 1;
            const anc_id = ancestors.items[i];
            const anc_idx = tree.resolveId(anc_id) orelse continue;
            setCurrentTarget(tree, event, .capture, anc_id, anc_idx);
            try self.invokeListeners(tree, &snapshot, anc_id, event, true);
            if (event.stop_propagation) return;
        }

        // 2. Target phase
        const resolved_target_idx = tree.resolveId(target_id) orelse return;
        setCurrentTarget(tree, event, .target, target_id, resolved_target_idx);
        try self.invokeListeners(tree, &snapshot, target_id, event, null);
        if (event.stop_propagation) return;

        // 3. Bubble phase: parent -> root
        for (ancestors.items) |anc_id| {
            const anc_idx = tree.resolveId(anc_id) orelse continue;
            setCurrentTarget(tree, event, .bubble, anc_id, anc_idx);
            try self.invokeListeners(tree, &snapshot, anc_id, event, false);
            if (event.stop_propagation) return;
        }
    }

    fn setCurrentTarget(
        tree: *const ui_core.UiTree,
        event: *UiEvent,
        phase: EventPhase,
        node_id: ui_core.UiNodeId,
        node_idx: usize,
    ) void {
        const local_pt = tree.screenToLocal(node_idx, event.pointer_x, event.pointer_y);
        event.phase = phase;
        event.current_target = node_id;
        event.local_x = local_pt.x;
        event.local_y = local_pt.y;
    }

    fn invokeListeners(
        self: *const EventRouter,
        tree: *const ui_core.UiTree,
        snapshot: *std.ArrayList(ListenerEntry),
        node_id: ui_core.UiNodeId,
        event: *UiEvent,
        capture_filter: ?bool,
    ) !void {
        snapshot.clearRetainingCapacity();
        for (self.listeners.items) |entry| {
            if (entry.node_id == node_id and entry.kind == event.kind) {
                if (capture_filter) |cf| {
                    if (entry.capture != cf) continue;
                }
                try snapshot.append(self.allocator, entry);
            }
        }
        for (snapshot.items) |entry| {
            // A prior listener may destroy this node or reuse its slot. Preserve
            // snapshot semantics for offNode(), but never invoke a dead identity.
            if (tree.resolveId(entry.node_id) == null) continue;
            entry.listener(entry.ctx, event);
            if (event.stop_propagation) return;
        }
    }
};
