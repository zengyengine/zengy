//! Modal focus stack, directional gamepad/keyboard navigation, and tooltip clamping.

const std = @import("std");
const ui_core = @import("ui_core.zig");

/// Direction for gamepad D-pad / arrow-key focus navigation.
pub const FocusDirection = enum {
    up,
    down,
    left,
    right,
};

/// Stores modal scope entries so closing a modal restores the previously focused node.
pub const FocusStack = struct {
    /// Modal scope entry pairing a modal root node with the previously focused node.
    pub const Entry = struct {
        modal_root: ui_core.UiNodeId,
        previous_focus: ?ui_core.UiNodeId,
    };

    entries: std.ArrayList(Entry) = .empty,

    /// Releases focus stack storage.
    pub fn deinit(self: *FocusStack, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }

    /// Pushes `modal_root` onto the stack, saving `previous_focus` for restoration on pop.
    pub fn pushModal(
        self: *FocusStack,
        allocator: std.mem.Allocator,
        modal_root: ui_core.UiNodeId,
        previous_focus: ?ui_core.UiNodeId,
    ) !void {
        try self.entries.append(allocator, .{
            .modal_root = modal_root,
            .previous_focus = previous_focus,
        });
    }

    /// Pops the topmost modal entry and returns the saved focus node to restore, if any.
    pub fn popModal(self: *FocusStack) ?ui_core.UiNodeId {
        const entry = self.entries.pop() orelse return null;
        return entry.previous_focus;
    }

    /// Returns true while at least one modal scope is active on the stack.
    pub fn hasModal(self: *const FocusStack) bool {
        return self.entries.items.len > 0;
    }
};

/// Returns true when UI currently consumes gameplay input (visible `.modal` layer, focused `.textbox`, or active pointer capture).
pub fn inputConsumed(tree: *const ui_core.UiTree) bool {
    if (tree.pointer_capture_node) |pc_idx| {
        if (pc_idx < tree.nodes.items.len and tree.nodes.items[pc_idx].alive) return true;
    }
    for (tree.roots.items) |r_idx| {
        const r = &tree.nodes.items[r_idx];
        if (r.alive and r.style.visible and r.style.layer == .modal) return true;
    }
    if (tree.focused_node) |f_idx| {
        if (f_idx < tree.nodes.items.len and tree.nodes.items[f_idx].alive and tree.nodes.items[f_idx].kind == .textbox) {
            return true;
        }
    }
    return false;
}

/// Finds the best focusable candidate in `dir` from `from_idx` (scoped within active modal if present).
pub fn navigateDirectional(tree: *const ui_core.UiTree, from_idx: ?usize, dir: FocusDirection) ?usize {
    var modal_root: ?usize = null;
    var ri = tree.roots.items.len;
    while (ri > 0) {
        ri -= 1;
        const r_idx = tree.roots.items[ri];
        const r = &tree.nodes.items[r_idx];
        if (r.alive and r.style.visible and r.style.layer == .modal) {
            modal_root = r_idx;
            break;
        }
    }

    var candidates: std.ArrayList(usize) = .empty;
    defer candidates.deinit(tree.allocator);

    for (tree.nodes.items, 0..) |n, idx| {
        if (!n.alive or !n.focusable or n.disabled or !tree.isEffectivelyVisible(idx)) continue;
        if (modal_root) |mr| {
            if (!isDescendantOf(tree, idx, mr)) continue;
        }
        candidates.append(tree.allocator, idx) catch return null;
    }
    if (candidates.items.len == 0) return null;

    const cur_idx = from_idx orelse return candidates.items[0];
    if (cur_idx >= tree.nodes.items.len or !tree.nodes.items[cur_idx].alive) return candidates.items[0];
    const cur = tree.nodes.items[cur_idx].layout;
    const cx = cur.x + cur.width * 0.5;
    const cy = cur.y + cur.height * 0.5;

    var best_idx: ?usize = null;
    var best_score: f32 = std.math.inf(f32);

    for (candidates.items) |c_idx| {
        if (c_idx == cur_idx) continue;
        const r = tree.nodes.items[c_idx].layout;
        const rx = r.x + r.width * 0.5;
        const ry = r.y + r.height * 0.5;
        const dx = rx - cx;
        const dy = ry - cy;

        const valid = switch (dir) {
            .up => dy < -1.0,
            .down => dy > 1.0,
            .left => dx < -1.0,
            .right => dx > 1.0,
        };
        if (!valid) continue;

        const primary = switch (dir) {
            .up, .down => @abs(dy),
            .left, .right => @abs(dx),
        };
        const secondary = switch (dir) {
            .up, .down => @abs(dx),
            .left, .right => @abs(dy),
        };
        const score = primary + secondary * 2.5;
        if (score < best_score) {
            best_score = score;
            best_idx = c_idx;
        }
    }
    return best_idx;
}

fn isDescendantOf(tree: *const ui_core.UiTree, idx: usize, ancestor: usize) bool {
    var cur: ?usize = idx;
    var guard: usize = 0;
    while (cur) |c| : (guard += 1) {
        if (c == ancestor) return true;
        if (c >= tree.nodes.items.len or guard > 1024) return false;
        cur = tree.nodes.items[c].parent;
    }
    return false;
}

/// Hover tooltip state with configurable delay and viewport clamping.
pub const TooltipState = struct {
    delay_s: f32 = 0.45,
    hover_time_s: f32 = 0.0,
    target_node: ?ui_core.UiNodeId = null,
    visible: bool = false,
    x: f32 = 0,
    y: f32 = 0,

    /// Advances tooltip hover timer and clamps tooltip placement to `(viewport_w, viewport_h)`.
    pub fn update(
        self: *TooltipState,
        hovered: ?ui_core.UiNodeId,
        dt: f32,
        px: f32,
        py: f32,
        tip_w: f32,
        tip_h: f32,
        viewport_w: f32,
        viewport_h: f32,
    ) void {
        if (hovered == null) {
            self.target_node = null;
            self.hover_time_s = 0.0;
            self.visible = false;
            return;
        }
        const same = if (self.target_node) |prev| @as(u64, @bitCast(prev)) == @as(u64, @bitCast(hovered.?)) else false;
        if (!same) {
            self.target_node = hovered;
            self.hover_time_s = @max(@as(f32, 0.0), dt);
            self.visible = self.hover_time_s >= self.delay_s;
        } else {
            self.hover_time_s += @max(@as(f32, 0.0), dt);
            if (self.hover_time_s >= self.delay_s) self.visible = true;
        }

        const margin: f32 = 8.0;
        const max_x = @max(margin, viewport_w - tip_w - margin);
        const max_y = @max(margin, viewport_h - tip_h - margin);
        self.x = std.math.clamp(px + 12.0, margin, max_x);
        self.y = std.math.clamp(py + 16.0, margin, max_y);
    }
};
