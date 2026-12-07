//! Typed UI drag-and-drop state with transaction validation and target-loss cancellation.

const std = @import("std");
const ui_core = @import("ui_core.zig");

/// Game-neutral payload carried by an active UI drag operation.
pub const DragPayload = struct {
    kind: u32 = 0,
    source_slot: u32 = 0,
    item_id: u64 = 0,
    count: u32 = 1,
    user_data: u64 = 0,
};

/// Callback invoked before completing a drop; returning `false` rejects the transaction
/// so UI never mutates game state without game approval.
pub const DropValidatorFn = *const fn (ctx: ?*anyopaque, payload: DragPayload, target_node: ui_core.UiNodeId) bool;

/// Manages an active drag operation, hover target, and safe cancellation.
pub const DragDropState = struct {
    active: bool = false,
    source_node: ?ui_core.UiNodeId = null,
    hover_target: ?ui_core.UiNodeId = null,
    payload: DragPayload = .{},
    pointer_x: f32 = 0,
    pointer_y: f32 = 0,
    drag_threshold_px: f32 = 4.0,
    start_x: f32 = 0,
    start_y: f32 = 0,
    threshold_met: bool = false,

    /// Starts a drag from `source` with `payload`.
    pub fn beginDrag(self: *DragDropState, source: ui_core.UiNodeId, payload: DragPayload, px: f32, py: f32) void {
        self.active = true;
        self.source_node = source;
        self.hover_target = null;
        self.payload = payload;
        self.pointer_x = px;
        self.pointer_y = py;
        self.start_x = px;
        self.start_y = py;
        self.threshold_met = false;
    }

    /// Updates pointer coordinates and current drop hover target.
    pub fn updateDrag(self: *DragDropState, px: f32, py: f32, target: ?ui_core.UiNodeId) void {
        if (!self.active) return;
        self.pointer_x = px;
        self.pointer_y = py;
        self.hover_target = target;
        if (!self.threshold_met) {
            const dx = px - self.start_x;
            const dy = py - self.start_y;
            if (@sqrt(dx * dx + dy * dy) >= self.drag_threshold_px) {
                self.threshold_met = true;
            }
        }
    }

    /// Cancels an active drag if either its source or hovered target node is no longer alive.
    pub fn validateAlive(self: *DragDropState, tree: *const ui_core.UiTree) void {
        if (!self.active) return;
        if (self.source_node) |src| {
            if (tree.resolveId(src) == null) {
                self.cancelDrag();
                return;
            }
        }
        if (self.hover_target) |tgt| {
            if (tree.resolveId(tgt) == null) {
                self.cancelDrag();
            }
        }
    }

    /// Attempts to drop onto `target`, invoking `validator` when non-null.
    /// Returns `true` only if the drop is accepted; always clears active drag state.
    pub fn drop(
        self: *DragDropState,
        tree: *const ui_core.UiTree,
        target: ui_core.UiNodeId,
        validator: ?DropValidatorFn,
        ctx: ?*anyopaque,
    ) bool {
        if (!self.active) return false;
        defer self.cancelDrag();
        if (tree.resolveId(target) == null) return false;
        if (self.source_node) |src| {
            if (tree.resolveId(src) == null) return false;
        }
        if (validator) |vfn| {
            return vfn(ctx, self.payload, target);
        }
        return true;
    }

    /// Cancels an active drag when Escape is pressed, returning `true` if a drag was cancelled.
    pub fn handleKeyCancel(self: *DragDropState, key_is_escape: bool) bool {
        if (!self.active or !key_is_escape) return false;
        self.cancelDrag();
        return true;
    }

    /// Cancels an active drag on focus loss, returning `true` if a drag was cancelled.
    pub fn handleFocusLost(self: *DragDropState) bool {
        if (!self.active) return false;
        self.cancelDrag();
        return true;
    }

    /// Cancels any active drag without applying changes.
    pub fn cancelDrag(self: *DragDropState) void {
        self.active = false;
        self.source_node = null;
        self.hover_target = null;
        self.payload = .{};
        self.pointer_x = 0;
        self.pointer_y = 0;
        self.start_x = 0;
        self.start_y = 0;
        self.threshold_met = false;
    }
};
