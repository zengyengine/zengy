//! Headless semantic accessibility snapshot builder for `UiTree`.

const std = @import("std");
const ui_core = @import("ui_core.zig");

/// Semantic accessibility role of a UI node.
pub const SemanticRole = enum {
    /// No semantic role assigned.
    none,
    /// Generic container or panel.
    panel,
    /// Static text label.
    label,
    /// Interactive button.
    button,
    /// Editable text input field.
    textbox,
    /// Scrollable or virtualized list container.
    list,
    /// Custom application-defined widget.
    custom,
};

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
};

/// Build a flat semantic accessibility snapshot of all live nodes in `tree`, appending entries to `out_nodes`.
pub fn buildSemanticSnapshot(
    allocator: std.mem.Allocator,
    tree: *const ui_core.UiTree,
    out_nodes: *std.ArrayList(SemanticNode),
) !void {
    for (tree.nodes.items, 0..) |node, idx| {
        if (!node.alive) continue;
        const role: SemanticRole = switch (node.kind) {
            .panel => .panel,
            .label => .label,
            .button => .button,
            .textbox => .textbox,
            .virtual_list => .list,
            .custom => .custom,
        };
        const label = if (node.text.len > 0) node.text else node.id;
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
        });
    }
}
