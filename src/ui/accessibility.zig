//! Headless semantic accessibility snapshot builder for `UiTree`.
//!
//! A platform adapter outside this module publishes the snapshot to the operating system
//! and returns assistive actions. Headless tests apply those actions directly.

const std = @import("std");
const ui_core = @import("ui_core.zig");
const text = @import("text");

/// Semantic accessibility role of a UI node.
pub const SemanticRole = ui_core.SemanticRole;

/// Accessible snapshot entry for a single live node in `UiTree`.
pub const SemanticNode = struct {
    /// Generational node handle in the source `UiTree`.
    id: ui_core.UiNodeId,
    /// Semantic role derived from the node's kind.
    role: SemanticRole,
    /// Accessible label text for the node.
    label: []const u8,
    /// Whether the node is disabled.
    disabled: bool,
    /// Whether the node currently holds keyboard focus.
    focused: bool,
    /// Whether the node is in a checked state.
    checked: bool,
    /// Whether the node is in a selected state.
    selected: bool,
    /// Whether an expandable node is open.
    expanded: bool,
    /// Text of the tooltip describing the node, if any.
    description: []const u8,
    /// Current slider or range value when the node publishes one. Null when the role has no value.
    value: ?f64 = null,
    /// Grapheme clusters from the same `TextLayout` the painter and the caret use. Zero when the node has no text.
    cluster_count: u32 = 0,
    /// Caret byte selected from that layout. Selection and a reader use this boundary.
    caret: u32 = 0,
};

/// Build a flat semantic accessibility snapshot of all live nodes in `tree`, appending entries to `out_nodes`.
pub fn buildSemanticSnapshot(
    allocator: std.mem.Allocator,
    tree: *const ui_core.UiTree,
    out_nodes: *std.ArrayList(SemanticNode),
) !void {
    for (tree.nodes.items, 0..) |node, idx| {
        if (!node.alive) continue;
        const role: SemanticRole = if (node.role != .none) node.role else switch (node.kind) {
            .panel => .panel,
            .label => .label,
            .button => .button,
            .textbox => .textbox,
            .virtual_list => .list,
            .custom => .custom,
        };
        // An explicit accessible name wins. Otherwise the label follows the visible text, so a
        // language or text change updates the name a reader would announce.
        const label = if (node.accessible_name.len > 0) node.accessible_name else if (node.text.len > 0) node.text else node.id;
        var cluster_count: u32 = 0;
        var caret: u32 = 0;
        if (label.len > 0) {
            var layout = try text.layoutText(allocator, label, 1);
            defer layout.deinit(allocator);
            cluster_count = @intCast(layout.clusters.len);
            caret = @intCast(layout.cursorAt(layout.size.width, 0));
        }
        try out_nodes.append(allocator, .{
            .id = .{
                .index = @intCast(idx),
                .generation = node.generation,
            },
            .role = role,
            .label = label,
            .disabled = node.disabled,
            .focused = node.focused,
            .checked = node.checked,
            .selected = node.selected,
            .expanded = node.expanded,
            .description = describedBy(tree, idx),
            .value = null,
            .cluster_count = cluster_count,
            .caret = caret,
        });
    }
}

/// Platform adapter that delivers semantic changes and returns assistive actions.
/// A headless test can supply a recorder. The Linux adapter lives outside this module.
pub const Adapter = struct {
    ctx: *anyopaque,
    publish: *const fn (ctx: *anyopaque, nodes: []const SemanticNode) void,
    poll: *const fn (ctx: *anyopaque) ?IncomingAction,
};

/// Action received from an adapter.
pub const IncomingAction = struct {
    id: ui_core.UiNodeId,
    action: AssistiveAction,
    value: []const u8,
};

/// Publishes the current semantic snapshot through `adapter`.
pub fn publishSnapshot(allocator: std.mem.Allocator, tree: *const ui_core.UiTree, adapter: Adapter) !void {
    var snapshot: std.ArrayList(SemanticNode) = .empty;
    defer snapshot.deinit(allocator);
    try buildSemanticSnapshot(allocator, tree, &snapshot);
    adapter.publish(adapter.ctx, snapshot.items);
}

/// Assistive action a reader or a headless test can apply to one node.
pub const AssistiveAction = enum {
    focus,
    activate,
    set_value,
};

/// Applies `action` to `id`. `value` is the new text for `set_value` and ignored otherwise.
/// Focus moves the tree focus. Activate marks the node focused; the widget runtime turns that into
/// its own activate event when a button behavior is attached. Set value replaces a textbox string.
/// Errors: `InvalidNode`, `UnsupportedAction`, `Disabled`.
pub fn applyAssistiveAction(
    tree: *ui_core.UiTree,
    id: ui_core.UiNodeId,
    action: AssistiveAction,
    value: []const u8,
) !void {
    const idx = tree.resolveId(id) orelse return error.InvalidNode;
    const node = &tree.nodes.items[idx];
    if (node.disabled) return error.Disabled;
    switch (action) {
        .focus => tree.setFocus(idx, true),
        .activate => {
            if (node.kind != .button and node.kind != .custom) return error.UnsupportedAction;
            tree.setFocus(idx, true);
        },
        .set_value => {
            if (node.kind != .textbox) return error.UnsupportedAction;
            tree.setFocus(idx, true);
            try tree.setNodeText(idx, value);
        },
    }
}

/// Text of the tooltip owned by `idx`.
fn describedBy(tree: *const ui_core.UiTree, idx: usize) []const u8 {
    for (tree.roots.items) |root| {
        const popup = &tree.nodes.items[root];
        if (!popup.alive or popup.role != .tooltip) continue;
        const owner = popup.owner orelse continue;
        if (tree.resolveId(owner) != idx) continue;
        for (popup.children.items) |child| {
            const child_text = tree.nodes.items[child].text;
            if (child_text.len > 0) return child_text;
        }
        return popup.text;
    }
    return "";
}
