//! Automatic Plume styling. Each widget registers one `WidgetManager` sync hook when it is
//! created, so hover, checked, editing and theme state repaint without application calls.

const std = @import("std");
const graphics = @import("graphics");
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

/// Colours of the bound node, tracked so that values set by the application survive.
const Channels = struct {
    bg: graphics.Color,
    text: graphics.Color,
    border: graphics.Color,

    fn of(node: *const ui_core.UiNode) Channels {
        return .{ .bg = node.style.bg_color, .text = node.style.text_color, .border = node.style.border_color };
    }
};

const NodeSync = struct {
    th: *const theme.UiTheme,
    kind: Kind,
    written: Channels,
    app_bg: bool = false,
    app_text: bool = false,
    app_border: bool = false,

    /// Decides who owns one colour: a value that is neither the last one written here nor the
    /// theme's value for `ref` was set by the application.
    fn claim(self: *const NodeSync, owned: *bool, current: graphics.Color, written: graphics.Color, ref: *u32) void {
        if (ref.* != 0) {
            if (theme.UiTheme.resolveRef(self.th, ref.*)) |themed| {
                if (std.meta.eql(current, themed)) {
                    owned.* = false;
                    return;
                }
            }
        }
        if (!std.meta.eql(current, written)) {
            owned.* = true;
            ref.* = 0;
        }
    }

    fn run(self: *NodeSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const id = node orelse return;
        const idx = ctx.tree.resolveId(id) orelse return;
        const n = &ctx.tree.nodes.items[idx];
        const before = Channels.of(n);
        self.claim(&self.app_bg, before.bg, self.written.bg, &n.style.bg_ref);
        self.claim(&self.app_text, before.text, self.written.text, &n.style.text_ref);
        self.claim(&self.app_border, before.border, self.written.border, &n.style.border_ref);

        self.restyle(ctx, id);

        const after = &ctx.tree.nodes.items[idx];
        if (self.app_bg) {
            after.style.bg_color = before.bg;
            after.style.bg_ref = 0;
        }
        if (self.app_text) {
            after.style.text_color = before.text;
            after.style.text_ref = 0;
        }
        if (self.app_border) {
            after.style.border_color = before.border;
            after.style.border_ref = 0;
        }
        self.written = Channels.of(after);
    }

    fn restyle(self: *NodeSync, ctx: *const ui_widgets.SyncContext, id: ui_core.UiNodeId) void {
        switch (self.kind) {
            .button => |meta| button.syncButtonStyle(ctx.tree, self.th, latestVariant(ctx.tree, meta)),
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

    /// The variant last applied to the node, which `setActiveTab` and similar calls change.
    fn latestVariant(tree: *const ui_core.UiTree, meta: button.ButtonStyleMeta) button.ButtonStyleMeta {
        var out = meta;
        const idx = tree.resolveId(meta.node) orelse return out;
        const variant = tree.nodes.items[idx].variant;
        if (variant != 0) out.variant = @fromBackingInt(@intCast(variant - 1));
        return out;
    }
};

/// Keeps `node` styled for as long as it lives. A second call for the same node replaces it.
pub fn bind(
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    tree: *const ui_core.UiTree,
    node: ui_core.UiNodeId,
    kind: Kind,
) !void {
    const idx = tree.resolveId(node) orelse return error.InvalidNode;
    try mgr.addSync(NodeSync, node, .{ .th = th, .kind = kind, .written = Channels.of(&tree.nodes.items[idx]) }, NodeSync.run);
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
