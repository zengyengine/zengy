//! Shared Text Editing Context (`TextEditState`) & Extensible Editor `UndoHistory` (`official.ui.widgets`).
//!
//! Centralizes keyboard shortcuts (`Ctrl+A/C/X/V/Z/Y`, `Ctrl+Shift+Z`, arrows, `Home/End`,
//! `Backspace/Delete`, `Shift` selection and `Ctrl` word motion) for every text-editable widget and provides an open, community-extensible
//! command history (`UndoHistory`) that connects UI widgets with future editor actions.

const std = @import("std");
const window = @import("window");
const ui_core = @import("ui_core");
const events = @import("events.zig");

/// Outcome returned by `TextEditState.processInput`.
pub const EditOutcome = struct {
    changed: bool = false,
    submitted: bool = false,
    cancelled: bool = false,
    consumed_undo_redo: bool = false,
};

/// Reusable text editing state (selection + 16-entry undo/redo stack) shared across all editable inputs.
pub const TextEditState = struct {
    /// Uncommitted IME composition, retained across frames with no editing event.
    preedit: [64]u8 = @splat(0),
    /// Number of bytes in `preedit`; this never changes the committed buffer.
    preedit_len: usize = 0,
    /// Platform-supplied codepoint selection start, or -1 when unspecified.
    preedit_start: i32 = -1,
    /// Platform-supplied codepoint selection length, or -1 when unspecified.
    preedit_selection_len: i32 = -1,
    undo_buf: [16][128]u8 = @splat(@splat(0)),
    undo_lens: [16]u8 = @splat(0),
    undo_count: u8 = 0,
    redo_buf: [16][128]u8 = @splat(@splat(0)),
    redo_lens: [16]u8 = @splat(0),
    redo_count: u8 = 0,
    /// Caret after the last typed character while typing continues one undo step. Null after any other edit.
    typing_caret: ?usize = null,

    /// Clears the selection and any active inline preedit on pointer click or external reset.
    pub fn clearSelection(self: *TextEditState, tree: *ui_core.UiTree, idx: usize) void {
        self.clearPreedit();
        if (tree.focused_node == idx) tree.clearTextSelection();
        if (idx < tree.nodes.items.len) tree.nodes.items[idx].selected = false;
        if (tree.focused_node == idx) tree.clearPreedit();
    }

    /// Drops composition without changing committed text or undo history.
    pub fn clearPreedit(self: *TextEditState) void {
        self.preedit_len = 0;
        self.preedit_start = -1;
        self.preedit_selection_len = -1;
    }

    /// Updates retained composition for the focused editor. Focus loss and
    /// committed input end the old composition; idle frames preserve it.
    pub fn syncPreedit(self: *TextEditState, input: *const window.InputService, focused: bool) void {
        if (!focused or input.last_text_len > 0) {
            self.clearPreedit();
            return;
        }
        if (!input.text_editing_updated) return;
        self.preedit_len = input.text_editing_len;
        @memcpy(self.preedit[0..self.preedit_len], input.text_editing[0..self.preedit_len]);
        self.preedit_start = input.text_editing_start;
        self.preedit_selection_len = input.text_editing_selection_len;
    }

    /// Longest text (bytes) a single undo snapshot can hold.
    pub const snapshot_capacity: usize = 128;

    fn pushSnap(bufs: *[16][128]u8, lens: *[16]u8, count: *u8, txt: []const u8) void {
        if (txt.len > snapshot_capacity) {
            // A truncated snapshot would make undo silently destroy content, so history that
            // cannot be restored faithfully is dropped instead.
            count.* = 0;
            return;
        }
        const n = txt.len;
        if (count.* > 0) {
            const top = count.* - 1;
            if (lens[top] == n and std.mem.eql(u8, bufs[top][0..n], txt[0..n])) return;
        }
        if (count.* >= 16) {
            for (0..15) |i| {
                bufs[i] = bufs[i + 1];
                lens[i] = lens[i + 1];
            }
            count.* = 15;
        }
        @memcpy(bufs[count.*][0..n], txt[0..n]);
        lens[count.*] = @intCast(n);
        count.* += 1;
    }

    /// Pushes current text to the undo stack and invalidates the redo stack. Text longer than
    /// `snapshot_capacity` clears the undo history instead of storing a truncated copy.
    pub fn pushUndo(self: *TextEditState, txt: []const u8) void {
        pushSnap(&self.undo_buf, &self.undo_lens, &self.undo_count, txt);
        self.redo_count = 0;
        self.typing_caret = null;
    }

    /// Clips clipboard text to what fits in `room` bytes without splitting a UTF-8 code point;
    /// single-line inputs also stop at the first line break.
    pub fn clipPaste(text: []const u8, room: usize, multiline: bool) []const u8 {
        var end = @min(text.len, room);
        if (!multiline) {
            if (std.mem.indexOfAny(u8, text[0..end], "\r\n")) |nl| end = nl;
        }
        return text[0..ui_core.UiTree.utf8Floor(text, end)];
    }

    fn copy(tree: *ui_core.UiTree, win_svc: ?*window.WindowService, allocator: std.mem.Allocator) !void {
        const ws = win_svc orelse return;
        const selected = try tree.copySelection(allocator) orelse return;
        defer allocator.free(selected);
        ws.setClipboardText(selected) catch {};
    }

    fn startsWord(text: []const u8, cursor: usize, typed: []const u8) bool {
        const pos = @min(cursor, text.len);
        if (pos == 0 or typed[0] == ' ') return true;
        return text[pos - 1] == ' ' or text[pos - 1] == '\n';
    }

    fn beginMove(tree: *ui_core.UiTree, extend: bool) void {
        if (!extend) {
            tree.clearTextSelection();
        } else if (tree.selection_anchor == null) {
            tree.selection_anchor = tree.text_cursor;
        }
    }

    fn endMove(tree: *ui_core.UiTree) void {
        const idx = tree.focused_node orelse return;
        tree.nodes.items[idx].selected = tree.selectionRange() != null;
    }

    fn moveExtending(tree: *ui_core.UiTree, extend: bool, delta: isize) void {
        beginMove(tree, extend);
        tree.moveTextCursor(delta);
        endMove(tree);
    }

    /// Processes all standard editing, clipboard, undo/redo, and cursor-navigation shortcuts. Cursor movement,
    /// deletion and undo/redo follow keyboard auto-repeat; the other shortcuts, `Enter` and `Escape` need a new press.
    pub fn processInput(
        self: *TextEditState,
        tree: *ui_core.UiTree,
        idx: usize,
        input: *const window.InputService,
        win_svc: ?*window.WindowService,
        allocator: std.mem.Allocator,
        max_len: usize,
        multiline: bool,
    ) !EditOutcome {
        var out = EditOutcome{};
        // The IME owns editing keys until it commits or explicitly cancels.
        // Applying Backspace/Enter to the committed buffer here would delete
        // unrelated text or submit a form while selecting an IME candidate.
        const composing = if (input.text_editing_updated) input.text_editing_len > 0 else self.preedit_len > 0;
        if (composing and input.last_text_len == 0) return out;
        const mod = input.modifiers;

        const shortcut = mod.isShortcut();
        if (shortcut and input.wasKeyPressed(window.KeyCode.a)) {
            _ = tree.selectAll();
            return out;
        }

        if (shortcut and !mod.shift and input.wasKeyPressedOrRepeated(window.KeyCode.z)) {
            if (self.undo_count > 0) {
                pushSnap(&self.redo_buf, &self.redo_lens, &self.redo_count, tree.nodes.items[idx].text);
                self.undo_count -= 1;
                self.typing_caret = null;
                const ulen = self.undo_lens[self.undo_count];
                try tree.setNodeText(idx, self.undo_buf[self.undo_count][0..ulen]);
                tree.text_cursor = ulen;
                self.clearSelection(tree, idx);
                out.changed = true;
                out.consumed_undo_redo = true;
            } else if (!input.wasKeyPressed(window.KeyCode.z)) {
                // A held shortcut stops at the end of this field's history; only a new press reaches the global one.
                out.consumed_undo_redo = true;
            }
            return out;
        }

        if (shortcut and (input.wasKeyPressedOrRepeated(window.KeyCode.y) or (mod.shift and input.wasKeyPressedOrRepeated(window.KeyCode.z)))) {
            if (self.redo_count > 0) {
                pushSnap(&self.undo_buf, &self.undo_lens, &self.undo_count, tree.nodes.items[idx].text);
                self.redo_count -= 1;
                self.typing_caret = null;
                const rlen = self.redo_lens[self.redo_count];
                try tree.setNodeText(idx, self.redo_buf[self.redo_count][0..rlen]);
                tree.text_cursor = rlen;
                self.clearSelection(tree, idx);
                out.changed = true;
                out.consumed_undo_redo = true;
            } else if (!input.wasKeyPressed(window.KeyCode.y) and !input.wasKeyPressed(window.KeyCode.z)) {
                out.consumed_undo_redo = true;
            }
            return out;
        }

        // Masked (password) fields never reach the clipboard.
        const masked = tree.nodes.items[idx].mask_char != null;
        if (shortcut and input.wasKeyPressed(window.KeyCode.c)) {
            if (!masked) try copy(tree, win_svc, allocator);
            return out;
        }

        if (shortcut and input.wasKeyPressed(window.KeyCode.x)) {
            // Cut removes only what is selected; without a selection it is a no-op.
            if (masked or tree.selectionRange() == null) return out;
            self.pushUndo(tree.nodes.items[idx].text);
            try copy(tree, win_svc, allocator);
            if (try tree.deleteSelection()) out.changed = true;
            return out;
        }

        if (shortcut and input.wasKeyPressed(window.KeyCode.v)) {
            if (win_svc) |ws| {
                if (ws.getClipboardText(allocator) catch null) |ct| {
                    defer allocator.free(ct);
                    self.pushUndo(tree.nodes.items[idx].text);
                    if (try tree.deleteSelection()) out.changed = true;
                    const room = max_len -| tree.nodes.items[idx].text.len;
                    const clipped = clipPaste(ct, room, multiline);
                    if (try tree.handleTextInput(clipped)) out.changed = true;
                }
            }
            return out;
        }

        if (!shortcut and input.last_text_len > 0) {
            const txt = input.last_text[0..input.last_text_len];
            // One undo step covers a typed word, not every key. Moving the caret or another edit starts a new step.
            const continues = self.typing_caret != null and self.typing_caret.? == tree.text_cursor;
            if (!continues or tree.selectionRange() != null or startsWord(tree.nodes.items[idx].text, tree.text_cursor, txt)) {
                self.pushUndo(tree.nodes.items[idx].text);
            }
            if (try tree.deleteSelection()) out.changed = true;
            const typed = clipPaste(txt, max_len -| tree.nodes.items[idx].text.len, true);
            if (typed.len > 0) {
                if (try tree.handleTextInput(typed)) out.changed = true;
            }
            self.typing_caret = tree.text_cursor;
        }

        // `Shift` extends the selection; `Ctrl` moves by word.
        const extend = mod.shift;
        if (input.wasKeyPressedOrRepeated(window.KeyCode.left)) {
            if (shortcut) {
                tree.setTextCursor(tree.wordBoundary(false), extend);
            } else if (!extend and tree.selectionRange() != null) {
                tree.setTextCursor(tree.selectionRange().?.start, false);
            } else moveExtending(tree, extend, -1);
        } else if (input.wasKeyPressedOrRepeated(window.KeyCode.right)) {
            if (shortcut) {
                tree.setTextCursor(tree.wordBoundary(true), extend);
            } else if (!extend and tree.selectionRange() != null) {
                tree.setTextCursor(tree.selectionRange().?.end, false);
            } else moveExtending(tree, extend, 1);
        } else if (input.wasKeyPressedOrRepeated(window.KeyCode.home)) {
            beginMove(tree, extend);
            tree.moveTextCursorLineEdge(false);
            endMove(tree);
        } else if (input.wasKeyPressedOrRepeated(window.KeyCode.end)) {
            beginMove(tree, extend);
            tree.moveTextCursorLineEdge(true);
            endMove(tree);
        } else if (multiline and input.wasKeyPressedOrRepeated(window.KeyCode.up)) {
            beginMove(tree, extend);
            tree.moveTextCursorVertical(-1);
            endMove(tree);
        } else if (multiline and input.wasKeyPressedOrRepeated(window.KeyCode.down)) {
            beginMove(tree, extend);
            tree.moveTextCursorVertical(1);
            endMove(tree);
        }

        if (input.wasKeyPressedOrRepeated(window.KeyCode.backspace) or input.wasKeyPressedOrRepeated(window.KeyCode.delete)) {
            const backwards = input.wasKeyPressedOrRepeated(window.KeyCode.backspace);
            self.pushUndo(tree.nodes.items[idx].text);
            if (shortcut and tree.selectionRange() == null) tree.setTextCursor(tree.wordBoundary(!backwards), true);
            if (backwards) {
                if (try tree.handleBackspace()) out.changed = true;
            } else if (try tree.handleDelete()) {
                out.changed = true;
            }
        }

        if (input.wasKeyPressed(window.KeyCode.enter)) {
            self.clearSelection(tree, idx);
            if (multiline) {
                if (tree.nodes.items[idx].text.len + 1 <= max_len) {
                    self.pushUndo(tree.nodes.items[idx].text);
                    if (try tree.handleTextInput("\n")) out.changed = true;
                }
            } else {
                out.submitted = true;
            }
        } else if (input.wasKeyPressed(window.KeyCode.escape)) {
            self.clearSelection(tree, idx);
            out.cancelled = true;
        }

        return out;
    }
};

/// Callback signature for custom editor/community undo and redo commands.
pub const UndoCallback = *const fn (ctx: ?*anyopaque) void;

/// Polymorphic command entry stored in `UndoHistory` (widget value snapshot or custom editor hook).
pub const UndoCommand = union(enum) {
    widget_bool: struct { node: ui_core.UiNodeId, prev: bool, next: bool },
    widget_f64: struct { node: ui_core.UiNodeId, prev: f64, next: f64 },
    widget_vec2: struct { node: ui_core.UiNodeId, prev: [2]f64, next: [2]f64 },
    widget_numeric: struct { node: ui_core.UiNodeId, prev: events.NumericValue, next: events.NumericValue },
    custom: struct {
        label: []const u8 = "",
        undo_fn: UndoCallback,
        redo_fn: UndoCallback,
        ctx: ?*anyopaque = null,
    },
};

/// Fixed-capacity (64-entry) unified Undo/Redo history shared across widgets and custom editor tools.
pub const UndoHistory = struct {
    entries: [64]UndoCommand = undefined,
    len: usize = 0,
    cursor: usize = 0,

    /// Appends `cmd` at `cursor`, discarding any invalidated redo tail.
    pub fn push(self: *UndoHistory, cmd: UndoCommand) void {
        if (self.cursor < self.entries.len) {
            self.entries[self.cursor] = cmd;
            self.cursor += 1;
            self.len = self.cursor;
        } else {
            for (0..self.entries.len - 1) |i| {
                self.entries[i] = self.entries[i + 1];
            }
            self.entries[self.entries.len - 1] = cmd;
            self.len = self.entries.len;
            self.cursor = self.entries.len;
        }
    }

    /// Convenience helper for custom editor/community commands (`MoveEntity`, `DeleteNode`, etc.).
    pub fn pushCustom(self: *UndoHistory, label: []const u8, undo_fn: UndoCallback, redo_fn: UndoCallback, ctx: ?*anyopaque) void {
        self.push(.{ .custom = .{ .label = label, .undo_fn = undo_fn, .redo_fn = redo_fn, .ctx = ctx } });
    }

    /// Returns the command to undo and moves `cursor` back, or `null` if at the beginning.
    pub fn stepUndo(self: *UndoHistory) ?UndoCommand {
        if (self.cursor == 0) return null;
        self.cursor -= 1;
        return self.entries[self.cursor];
    }

    /// Returns the command to redo and advances `cursor`, or `null` if at the tip.
    pub fn stepRedo(self: *UndoHistory) ?UndoCommand {
        if (self.cursor >= self.len) return null;
        const cmd = self.entries[self.cursor];
        self.cursor += 1;
        return cmd;
    }
};
