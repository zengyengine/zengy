//! Automatic Plume styling. Each widget registers one `WidgetManager` sync hook when it is
//! created, so hover, checked, editing and theme state repaint without application calls.

const std = @import("std");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("theme.zig");
const tokens = @import("tokens.zig");
const skin = @import("skin.zig");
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
    surface: Surface,
};

/// Tokens of a widget whose look depends only on the state of its node. `null` paints nothing.
pub const Surface = struct {
    level: theme.SurfaceLevel,
    bg: ?tokens.ThemeToken = null,
    bg_hover: ?tokens.ThemeToken = null,
    bg_pressed: ?tokens.ThemeToken = null,
    bg_selected: ?tokens.ThemeToken = null,
    border: ?tokens.ThemeToken = null,
    border_hover: ?tokens.ThemeToken = null,
    /// Shows keyboard focus on the border.
    focus_border: bool = false,

    fn paint(self: *const Surface, tree: *ui_core.UiTree, th: *const theme.UiTheme, idx: usize) void {
        const s: skin.States = .of(&tree.nodes.items[idx]);
        const hot = s.hovered and !s.disabled;
        if (skin.steady(tree, idx, s, 1)) return;
        skin.open(tree, idx);
        const bg = if (s.checked and self.bg_selected != null)
            self.bg_selected
        else if (s.pressed and hot)
            self.bg_pressed orelse self.bg_hover orelse self.bg
        else if (hot) self.bg_hover orelse self.bg else self.bg;
        skin.paint(tree, idx, th, .bg, bg, self.level);
        if (s.checked and self.bg_selected != null) skin.emphasize(tree, idx, &.{.bg});
        if (self.border != null) {
            skin.paint(tree, idx, th, .border, if (hot) self.border_hover orelse self.border else self.border, self.level);
        }
        if (self.focus_border and s.focused) {
            skin.paint(tree, idx, th, .border, .field_border_focus, self.level);
            skin.emphasizeFocus(tree, idx);
        }
        skin.close(tree, idx, s);
        skin.settle(tree, idx, 1);
    }
};

const NodeSync = struct {
    th: *const theme.UiTheme,
    kind: Kind,

    fn run(self: *NodeSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        self.restyle(ctx.tree, ctx.manager, node orelse return);
    }

    fn restyle(self: *const NodeSync, tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, id: ui_core.UiNodeId) void {
        const idx = tree.resolveId(id) orelse return;
        switch (self.kind) {
            .button => |meta| button.syncButtonStyle(tree, self.th, latestVariant(tree, meta)),
            .tab => |meta| button.syncTabStyle(tree, self.th, meta),
            .toggle => |meta| toggles.syncToggleStyle(tree, self.th, meta),
            .slider => |meta| inputs.syncSlider(tree, mgr, self.th, meta),
            .range_slider => |handles| inputs.syncRangeSlider(tree, mgr, handles),
            .text_input => inputs.syncTextInput(tree, self.th, id),
            .number_input => inputs.syncNumberInput(tree, mgr, self.th, id),
            .menu_item => overlays.syncMenuItem(tree, self.th, id),
            .list_row => overlays.syncListRow(tree, self.th, id),
            .tree_row => tooling.syncTreeRow(tree, mgr, self.th, id),
            .surface => |surface| surface.paint(tree, self.th, idx),
        }
    }

    /// The variant last applied to the node, which `syncButtonStyle` calls change.
    fn latestVariant(tree: *const ui_core.UiTree, meta: button.ButtonStyleMeta) button.ButtonStyleMeta {
        var out = meta;
        const idx = tree.resolveId(meta.node) orelse return out;
        const variant = tree.nodes.items[idx].variant;
        if (variant != 0) out.variant = @fromBackingInt(@intCast(variant - 1));
        return out;
    }
};

/// Keeps `node` styled for as long as it lives, starting now. A second call for the same node
/// replaces it.
pub fn bind(
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    tree: *ui_core.UiTree,
    node: ui_core.UiNodeId,
    kind: Kind,
) !void {
    const idx = tree.resolveId(node) orelse return error.InvalidNode;
    const hook: NodeSync = .{ .th = th, .kind = kind };
    try mgr.addSync(NodeSync, node, hook, NodeSync.run);
    if (skin.of(tree, idx)) |own| own.managed = true;
    hook.restyle(tree, mgr, node);
}

const ThemeWatch = struct {
    const capacity = 16;
    const Entry = struct { th: *const theme.UiTheme, fingerprint: u64 };

    entries: [capacity]Entry = undefined,
    count: usize = 0,

    fn run(self: *ThemeWatch, ctx: *const ui_widgets.SyncContext, _: ?ui_core.UiNodeId) void {
        const tree = ctx.tree;
        if (self.count > 0) tree.focus_ring_override = self.entries[0].th.color(.focus_ring, .base);
        var changed: [capacity]bool = @splat(false);
        for (self.entries[0..self.count], 0..) |*entry, i| {
            const current = entry.th.fingerprint();
            changed[i] = current != entry.fingerprint;
            entry.fingerprint = current;
        }
        var repainted = false;
        for (0..tree.nodes.items.len) |idx| {
            const n = &tree.nodes.items[idx];
            if (!n.alive) continue;
            if (skin.of(tree, idx)) |own| {
                const watched = self.changedTheme(&changed, own.th);
                own.watched = watched != null;
                const dirty = watched orelse false;
                // Parts without a hook of their own still follow hover, focus and disabled.
                const states: skin.States = .of(n);
                const moved = !own.managed and own.reactive and !std.meta.eql(states, own.states);
                if (moved) own.states = states;
                if (dirty or moved) skin.refresh(tree, idx);
                continue;
            }
            const s = &n.style;
            if (s.bg_ref | s.text_ref | s.border_ref | s.icon_ref == 0) continue;
            const th = skin.inheritedTheme(tree, idx) orelse if (self.count > 0) self.entries[0].th else continue;
            if (!(self.changedTheme(&changed, th) orelse false)) continue;
            if (th.resolveRef(s.bg_ref)) |c| s.bg_color = c;
            if (th.resolveRef(s.text_ref)) |c| s.text_color = c;
            if (th.resolveRef(s.border_ref)) |c| s.border_color = c;
            if (n.paint_extra == .icon) {
                if (th.resolveRef(s.icon_ref)) |c| n.paint_extra.icon.color = c;
            }
            repainted = true;
        }
        if (repainted) tree.markPaintDirty();
    }

    /// `null` for a theme that is not watched.
    fn changedTheme(self: *const ThemeWatch, changed: *const [capacity]bool, th: *const theme.UiTheme) ?bool {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.th == th) return changed[i];
        }
        return null;
    }
};

/// Repaints the nodes that use `th` whenever it changes. Up to 16 themes can be watched; the
/// first one also colours the focus ring. `th` must stay valid until `unwatchTheme`.
pub fn watchTheme(mgr: *ui_widgets.WidgetManager, th: *const theme.UiTheme) !void {
    if (mgr.syncState(ThemeWatch, null) == null) try mgr.addSync(ThemeWatch, null, .{}, ThemeWatch.run);
    const watch = mgr.syncState(ThemeWatch, null).?;
    for (watch.entries[0..watch.count]) |*entry| {
        if (entry.th == th) return;
    }
    if (watch.count == ThemeWatch.capacity) return error.TooManyThemes;
    watch.entries[watch.count] = .{ .th = th, .fingerprint = th.fingerprint() };
    watch.count += 1;
}

/// Stops watching `th`. Call it before the theme goes away.
pub fn unwatchTheme(mgr: *ui_widgets.WidgetManager, th: *const theme.UiTheme) void {
    const watch = mgr.syncState(ThemeWatch, null) orelse return;
    for (watch.entries[0..watch.count], 0..) |entry, i| {
        if (entry.th != th) continue;
        std.mem.copyForwards(ThemeWatch.Entry, watch.entries[i .. watch.count - 1], watch.entries[i + 1 .. watch.count]);
        watch.count -= 1;
        return;
    }
}

/// Removes every hook installed by this module.
pub fn removeAll(mgr: *ui_widgets.WidgetManager) void {
    mgr.removeSync(NodeSync);
    mgr.removeSync(ThemeWatch);
}
