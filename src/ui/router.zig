//! Stack-based screen router (`UiRouter`) and auto-expiring notification queue (`ToastQueue`).

const std = @import("std");
const ui_core = @import("ui_core.zig");

/// Entry on the `UiRouter` screen stack.
pub const ScreenEntry = struct {
    root_id: ui_core.UiNodeId,
    restore_focus_id: ?ui_core.UiNodeId = null,
};

/// Stack-based screen manager (`push`, `pop`, `replace`) that toggles screen visibility
/// and preserves focus across transitions.
pub const UiRouter = struct {
    allocator: std.mem.Allocator,
    stack: std.ArrayList(ScreenEntry) = .empty,

    /// Initializes an empty `UiRouter`.
    pub fn init(allocator: std.mem.Allocator) UiRouter {
        return .{ .allocator = allocator };
    }

    /// Releases router stack storage.
    pub fn deinit(self: *UiRouter) void {
        self.stack.deinit(self.allocator);
    }

    /// Returns the currently active top screen `UiNodeId`, or `null` if empty.
    pub fn activeScreen(self: *const UiRouter) ?ui_core.UiNodeId {
        if (self.stack.items.len == 0) return null;
        return self.stack.items[self.stack.items.len - 1].root_id;
    }

    /// Pushes `screen_id` onto the stack, hiding the previous top screen and showing `screen_id`.
    pub fn push(self: *UiRouter, tree: *ui_core.UiTree, screen_id: ui_core.UiNodeId) !void {
        if (tree.resolveId(screen_id) == null) return error.InvalidNode;
        try self.stack.ensureUnusedCapacity(self.allocator, 1);
        const prev_focus = if (tree.focused_node) |fi| tree.idOf(fi) else null;
        if (self.stack.items.len > 0) {
            const top = &self.stack.items[self.stack.items.len - 1];
            top.restore_focus_id = prev_focus;
            if (tree.resolveId(top.root_id)) |idx| {
                tree.nodes.items[idx].style.visible = false;
            }
        }
        self.stack.appendAssumeCapacity(.{ .root_id = screen_id });
        if (tree.resolveId(screen_id)) |idx| {
            tree.nodes.items[idx].style.visible = true;
            tree.markLayoutDirty();
            tree.sanitizeFocus();
        }
    }

    /// Pops the top screen, hiding it and restoring visibility and focus to the previous screen.
    pub fn pop(self: *UiRouter, tree: *ui_core.UiTree) ?ui_core.UiNodeId {
        if (self.stack.items.len == 0) return null;
        const popped = self.stack.pop().?;
        if (tree.resolveId(popped.root_id)) |idx| {
            tree.nodes.items[idx].style.visible = false;
        }
        if (self.stack.items.len > 0) {
            const top = self.stack.items[self.stack.items.len - 1];
            if (tree.resolveId(top.root_id)) |idx| {
                tree.nodes.items[idx].style.visible = true;
            }
            var restored_focus = false;
            if (top.restore_focus_id) |fid| {
                if (tree.resolveId(fid)) |fidx| {
                    tree.setFocus(fidx, true);
                    restored_focus = true;
                }
            }
            if (!restored_focus) {
                tree.sanitizeFocus();
            }
        } else {
            tree.sanitizeFocus();
        }
        tree.markLayoutDirty();
        return popped.root_id;
    }

    /// Replaces the current top screen with `screen_id`.
    pub fn replace(self: *UiRouter, tree: *ui_core.UiTree, screen_id: ui_core.UiNodeId) !void {
        if (tree.resolveId(screen_id) == null) return error.InvalidNode;
        try self.stack.ensureUnusedCapacity(self.allocator, 1);
        _ = self.pop(tree);
        try self.push(tree, screen_id);
    }
};

/// Single notification item managed by `ToastQueue`.
pub const ToastItem = struct {
    id: u64,
    message: []const u8,
    remaining_s: f32,
    priority: i32 = 0,
};

/// Bounded, auto-expiring notification queue for HUD/overlay toasts.
pub const ToastQueue = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(ToastItem) = .empty,
    next_id: u64 = 1,
    max_visible: usize = 4,

    /// Initializes an empty `ToastQueue`.
    pub fn init(allocator: std.mem.Allocator) ToastQueue {
        return .{ .allocator = allocator };
    }

    /// Releases queued toast messages and storage.
    pub fn deinit(self: *ToastQueue) void {
        for (self.items.items) |it| self.allocator.free(it.message);
        self.items.deinit(self.allocator);
    }

    /// Enqueues a toast with `duration_s` and `priority`, returning its assigned ID.
    pub fn push(self: *ToastQueue, message: []const u8, duration_s: f32, priority: i32) !u64 {
        const id = self.next_id;
        self.next_id += 1;
        const duped = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(duped);
        try self.items.append(self.allocator, .{
            .id = id,
            .message = duped,
            .remaining_s = @max(0.0, duration_s),
            .priority = priority,
        });
        while (self.items.items.len > self.max_visible) {
            var lowest: usize = 0;
            for (self.items.items, 0..) |item, index| {
                if (item.priority < self.items.items[lowest].priority) lowest = index;
            }
            const removed = self.items.orderedRemove(lowest);
            self.allocator.free(removed.message);
        }
        return id;
    }

    /// Advances timers by `dt` seconds and removes expired toasts.
    pub fn step(self: *ToastQueue, dt: f32) void {
        if (!std.math.isFinite(dt) or dt <= 0.0) return;
        var i: usize = 0;
        while (i < self.items.items.len) {
            self.items.items[i].remaining_s -= dt;
            if (self.items.items[i].remaining_s <= 0.0) {
                const removed = self.items.orderedRemove(i);
                self.allocator.free(removed.message);
            } else {
                i += 1;
            }
        }
    }
};
