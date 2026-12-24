//! Automatic Plume styling. Each widget registers one `WidgetManager` sync hook when it is
//! created, so hover, checked, editing and theme state repaint without application calls.

const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("theme.zig");
const button = @import("controls/button.zig");
const toggles = @import("controls/toggles.zig");
const inputs = @import("controls/inputs.zig");
const overlays = @import("controls/overlays.zig");
const tooling = @import("controls/tooling.zig");

/// What to restyle on a node.
pub const Kind = union(enum) {
    button: button.ButtonStyleMeta,
    tab: button.ButtonStyleMeta,
    toggle: toggles.ToggleVisualMeta,
    slider: inputs.SliderVisualMeta,
    range_slider: inputs.RangeSliderHandles,
    text_input,
    number_input,
    menu_item,
    list_row,
    tree_row,
};

const NodeSync = struct {
    th: *const theme.UiTheme,
    kind: Kind,

    fn run(self: *NodeSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const id = node orelse return;
        switch (self.kind) {
            .button => |meta| button.syncButtonStyle(ctx.tree, self.th, meta),
            .tab => |meta| {
                var styled = meta;
                const idx = ctx.tree.resolveId(meta.node) orelse return;
                styled.variant = button.ButtonVariant.selected(ctx.tree.nodes.items[idx].selected);
                button.syncButtonStyle(ctx.tree, self.th, styled);
            },
            .toggle => |meta| toggles.syncToggleStyle(ctx.tree, self.th, meta),
            .slider => |meta| inputs.syncSlider(ctx.tree, ctx.manager, self.th, meta),
            .range_slider => |handles| inputs.syncRangeSlider(ctx.tree, ctx.manager, handles),
            .text_input => inputs.syncTextInput(ctx.tree, self.th, id),
            .number_input => inputs.syncNumberInput(ctx.tree, ctx.manager, self.th, id),
            .menu_item => overlays.syncMenuItem(ctx.tree, self.th, id),
            .list_row => overlays.syncListRow(ctx.tree, self.th, id),
            .tree_row => tooling.syncTreeRow(ctx.tree, ctx.manager, self.th, id),
        }
    }
};

/// Keeps `node` styled for as long as it lives. A second call for the same node replaces it.
pub fn bind(mgr: *ui_widgets.WidgetManager, th: *const theme.UiTheme, node: ui_core.UiNodeId, kind: Kind) !void {
    try mgr.addSync(NodeSync, node, .{ .th = th, .kind = kind }, NodeSync.run);
}

const ThemeWatch = struct {
    th: *const theme.UiTheme,
    fingerprint: u64,

    fn run(self: *ThemeWatch, ctx: *const ui_widgets.SyncContext, _: ?ui_core.UiNodeId) void {
        ctx.tree.focus_ring_override = self.th.color(.focus_ring, .base);
        const current = self.th.fingerprint();
        if (current == self.fingerprint) return;
        self.fingerprint = current;
        ctx.tree.recolor(self.th, theme.UiTheme.resolveRef);
    }
};

/// Repaints every themed node when `th` changes.
pub fn watchTheme(mgr: *ui_widgets.WidgetManager, th: *const theme.UiTheme) !void {
    try mgr.addSync(ThemeWatch, null, .{ .th = th, .fingerprint = th.fingerprint() }, ThemeWatch.run);
}

/// Removes every hook installed by this module.
pub fn removeAll(mgr: *ui_widgets.WidgetManager) void {
    mgr.removeSync(NodeSync);
    mgr.removeSync(ThemeWatch);
}
