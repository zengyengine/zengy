//! Advanced Tooling Controls: Tabs, SplitPane & TreeView (`official.ui.plume`).

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const tokens = @import("../tokens.zig");
const style = @import("../style.zig");
const sync = @import("../sync.zig");
const rounded = @import("../rounded_corners.zig");
const button = @import("button.zig");

/// Handles for a horizontal `tabStrip` (`Wheel | RGB | HSL`, etc.).
pub const TabStripHandles = struct {
    root: ui_core.UiNodeId,
    tab_buttons: [16]?button.ButtonStyleMeta = @splat(null),
    count: usize = 0,
    active_idx: usize = 0,
};

/// Optional settings of `tabStripEx`.
pub const TabStripOptions = struct {
    /// Tabs run top to bottom, and the up and down arrows move between them.
    vertical: bool = false,
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of the tabs of this strip only.
    style: ?*const style.PartStyle = null,
};

/// Creates a segmented tab strip.
pub fn tabStrip(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    labels: []const []const u8,
    active_idx: usize,
    tag_prefix: []const u8,
    level: theme.SurfaceLevel,
) !TabStripHandles {
    return tabStripEx(tree, mgr, th, parent, labels, active_idx, tag_prefix, level, .{});
}

/// `tabStrip` with an orientation and styles.
pub fn tabStripEx(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    labels: []const []const u8,
    active_idx: usize,
    tag_prefix: []const u8,
    level: theme.SurfaceLevel,
    opts: TabStripOptions,
) !TabStripHandles {
    if (labels.len > 16) return error.TooManyItems;
    const root_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = if (opts.vertical) .column else .row,
            .padding = 0,
            .gap = 0,
            .bg_color = th.color(.tab_strip_bg, level),
            .bg_ref = theme.ref(.tab_strip_bg, level),
        },
    }, .{ .part = .tab_strip, .min_height = .{ .metric = .row_height }, .radius = .{ .metric = .corner_radius } });

    var handles = TabStripHandles{
        .root = tree.idOf(root_idx).?,
        .active_idx = active_idx,
    };

    const n = labels.len;
    for (0..n) |i| {
        const corners: rounded.RoundedCorners = if (n == 1)
            .all
        else if (i == 0)
            if (opts.vertical) .top else .left
        else if (i + 1 == n)
            if (opts.vertical) .bottom else .right
        else
            .none;
        handles.tab_buttons[i] = try button.button(tree, mgr, th, root_idx, .{
            .label = labels[i],
            .variant = button.ButtonVariant.selected(i == active_idx),
            .corners = corners,
            .width_spec = if (opts.vertical) .{ .percent = 100 } else .{ .grow = 1.0 },
            .class = opts.class,
            .style = opts.style,
            .tag = tag_prefix,
            .level = level,
        });
        // Selection follows clicks and the arrow keys and is reported as `.value_index` on `root`.
        const meta = handles.tab_buttons[i].?;
        tree.nodes.items[tree.resolveId(meta.node).?].selected = i == active_idx;
        _ = try mgr.attach(meta.node, tag_prefix, .{ .tabs = .{ .active_tab = i, .list = handles.root, .vertical = opts.vertical } });
        try sync.bind(mgr, th, tree, meta.node, .{ .tab = meta });
        handles.count += 1;
    }
    tree.nodes.items[root_idx].role = .tab_list;

    return handles;
}

/// Updates active tab styling across `TabStripHandles`.
pub fn setActiveTab(
    tree: *ui_core.UiTree,
    th: *const theme.UiTheme,
    handles: *TabStripHandles,
    new_active: usize,
) void {
    handles.active_idx = new_active;
    for (0..handles.count) |i| {
        if (handles.tab_buttons[i]) |*meta| {
            meta.variant = button.ButtonVariant.selected(i == new_active);
            if (tree.resolveId(meta.node)) |idx| tree.nodes.items[idx].selected = i == new_active;
            button.syncTabStyle(tree, th, meta.*);
        }
    }
}

/// Creates a 2-pane horizontal split container with a draggable 4px divider handle.
pub fn splitPaneHorizontal(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    left_grow: f32,
    right_grow: f32,
) !struct { root: usize, left: usize, handle: usize, right: usize } {
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .padding = 0,
            .gap = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});
    const left = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = left_grow },
            .padding = 4,
            .gap = 4,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});
    const handle = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .custom,
        .cursor = .ew_resize,
        .style = .{
            .width = 4,
            .min_height = 24,
            .padding = 0,
            .bg_color = th.color(.split_divider, .base),
            .bg_ref = theme.ref(.split_divider, .base),
        },
    }, .{ .part = .split_divider });
    const right = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = right_grow },
            .padding = 4,
            .gap = 4,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});
    const divider = tree.idOf(handle).?;
    try sync.bind(mgr, th, tree, divider, .{ .surface = .{ .level = .base, .bg = .split_divider, .bg_hover = .split_divider_hover } });
    tree.nodes.items[handle].focusable = true;
    _ = try mgr.attach(divider, "", .{ .split_handle = .{ .before = tree.idOf(left).?, .after = tree.idOf(right).? } });
    return .{ .root = root, .left = left, .handle = handle, .right = right };
}

/// Handles for a hierarchical `treeItem` row with optional collapsible children container.
pub const TreeItemHandles = struct {
    row: usize,
    chevron: ui_core.UiNodeId,
    children_box: usize,
    eye_btn: ?ui_core.UiNodeId = null,
    has_children: bool = true,
    level: theme.SurfaceLevel = .higher,
};

/// Looks of the parts of a tree item.
pub const TreeItemStyle = struct {
    row: ?*const style.PartStyle = null,
    chevron: ?*const style.PartStyle = null,
    icon: ?*const style.PartStyle = null,
    label: ?*const style.PartStyle = null,
};

/// Customization options for `treeItemEx`.
pub const TreeItemOptions = struct {
    expanded: bool = true,
    has_children: bool = true,
    icon: ?graphics.IconKind = null,
    /// Icon from a file, shown instead of `icon`. See `svg.Icon.shape`.
    shape: ?ui_core.IconShape = null,
    icon_color: ?graphics.Color = null,
    show_visibility_toggle: bool = false,
    visible_state: bool = true,
    indent_px: f32 = 16.0,
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this item only.
    style: TreeItemStyle = .{},
    level: theme.SurfaceLevel = .higher,
};

/// Creates a `treeView` container.
pub fn treeView(tree: *ui_core.UiTree, th: *const theme.UiTheme, parent: ?usize, level: theme.SurfaceLevel) !usize {
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .padding = 4,
            .gap = 2,
            .bg_color = th.color(.pane_body_bg, level),
            .bg_ref = theme.ref(.pane_body_bg, level),
            .border_color = th.color(.group_border, level),
            .border_ref = theme.ref(.group_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .tree, .radius = .{ .metric = .corner_radius } });
    tree.nodes.items[root].role = .tree;
    return root;
}

/// Creates a hierarchical `treeItem` with disclosure toggle and indented `children_box`.
pub fn treeItem(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: usize,
    label_text: []const u8,
    expanded: bool,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !TreeItemHandles {
    return treeItemEx(tree, mgr, th, parent, label_text, .{
        .expanded = expanded,
        .has_children = true,
        .level = level,
    }, tag);
}

/// Creates a customizable hierarchical `treeItemEx` with Lucide chevron + icon and indented `children_box`.
pub fn treeItemEx(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: usize,
    label_text: []const u8,
    opts: TreeItemOptions,
    tag: []const u8,
) !TreeItemHandles {
    const outer = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{ .direction = .column, .padding = 0, .gap = 1, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
    }, .{});
    const children_box = try skin.create(tree, th, outer, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .padding_edges = .{ .left = opts.indent_px, .top = 0, .right = 0, .bottom = 0 },
            .gap = 1,
            .visible = opts.expanded and opts.has_children,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});
    const row = try skin.create(tree, th, outer, .{
        .id = "",
        .kind = .panel,
        .focusable = true,
        .cursor = .pointer,
        .style = .{
            .direction = .row,
            .align_items = .center,
            .min_height = 22,
            .padding_edges = ui_core.Edges.xy(6, 2),
            .gap = 5,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{ .part = .tree_row, .radius = .{ .metric = .detail_radius } });
    const chev = try skin.create(tree, th, row, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .icon_ref = theme.ref(.text_dim, opts.level),
            .width = 12,
            .height = 12,
            .min_height = 12,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = if (opts.has_children) .{
            .icon = .{
                .kind = if (opts.expanded) .chevron_down else .chevron_right,
                .size = 11,
                .color = th.color(.text_dim, opts.level),
            },
        } else .none,
    }, .{ .part = .tree_chevron });
    const icon_token: tokens.ThemeToken = if (opts.has_children) .tree_icon else .tree_icon_leaf;
    const item_icon = opts.icon orelse (if (opts.has_children) graphics.IconKind.folder else graphics.IconKind.file);
    const ico = try skin.create(tree, th, row, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .icon_ref = if (opts.icon_color == null) theme.ref(icon_token, opts.level) else 0,
            .width = 14,
            .height = 14,
            .min_height = 14,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = .{
            .icon = .{
                .kind = item_icon,
                .shape = opts.shape,
                .size = 13,
                .color = opts.icon_color orelse th.color(icon_token, opts.level),
            },
        },
    }, .{ .part = .tree_icon });
    const lbl = try skin.create(tree, th, row, .{
        .id = "",
        .kind = .label,
        .pickable = false,
        .text = label_text,
        .style = .{
            .padding = 0,
            .min_height = 16,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = th.color(if (opts.visible_state) .text_main else .text_dim, opts.level),
            .text_ref = theme.ref(if (opts.visible_state) .text_main else .text_dim, opts.level),
        },
    }, .{ .part = .tree_label, .font = .font_small });
    var eye_id: ?ui_core.UiNodeId = null;
    if (opts.show_visibility_toggle) {
        _ = try skin.create(tree, th, row, .{
            .id = "",
            .kind = .panel,
            .pickable = false,
            .style = .{ .width_spec = .{ .grow = 1.0 }, .min_height = 1, .padding = 0, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
        }, .{});
        const eb = try skin.create(tree, th, row, .{
            .id = "",
            .kind = .button,
            .focusable = true,
            .cursor = .pointer,
            .style = .{
                .icon_ref = theme.ref(if (opts.visible_state) .text_main else .text_dim, opts.level),
                .width = 18,
                .height = 18,
                .min_height = 18,
                .padding = 0,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            },
            .paint_extra = .{
                .icon = .{
                    .kind = if (opts.visible_state) .eye else .eye_off,
                    .size = 13,
                    .color = th.color(if (opts.visible_state) .text_main else .text_dim, opts.level),
                },
            },
        }, .{ .part = .button_plain });
        eye_id = tree.idOf(eb).?;
        _ = try mgr.attach(eye_id.?, tag, .{
            .checkbox = .{
                .checked = opts.visible_state,
                .fast_click = true,
            },
        });
    }
    _ = try mgr.attach(tree.idOf(row).?, tag, .{
        .disclosure = .{
            .expanded = opts.expanded,
            .target_body = tree.idOf(children_box).?,
        },
    });
    // Swap so row precedes children_box.
    const ch = &tree.nodes.items[outer].children;
    if (ch.items.len == 2) {
        const tmp = ch.items[0];
        ch.items[0] = ch.items[1];
        ch.items[1] = tmp;
    }
    tree.nodes.items[row].role = .tree_item;
    try skin.dress(tree, outer, opts.class, &.{
        .{ row, opts.style.row },
        .{ chev, opts.style.chevron },
        .{ ico, opts.style.icon },
        .{ lbl, opts.style.label },
    });
    try sync.bind(mgr, th, tree, tree.idOf(row).?, .tree_row);
    return .{
        .row = row,
        .chevron = tree.idOf(chev).?,
        .children_box = children_box,
        .eye_btn = eye_id,
        .has_children = opts.has_children,
        .level = opts.level,
    };
}

/// Synchronizes hover highlight, disclosure chevron icon, and optional visibility eye toggle on a `treeItem` row.
pub fn syncTreeRow(tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, th: *const theme.UiTheme, node_id: ui_core.UiNodeId) void {
    const idx = tree.resolveId(node_id) orelse return;
    const level = theme.inheritedLevel(tree, idx);
    const n = &tree.nodes.items[idx];
    if (n.kind != .panel or n.children.items.len == 0) return;
    const s: skin.States = .of(n);
    const row_key = 32 + @as(u64, @backingInt(level));
    if (!skin.steady(tree, idx, s, row_key)) {
        skin.open(tree, idx);
        skin.paint(tree, idx, th, .bg, if (s.checked) .item_selected else if (s.hovered) .item_hover else null, level);
        if (s.checked) skin.emphasize(tree, idx, &.{.bg});
        skin.close(tree, idx, s);
        skin.settle(tree, idx, row_key);
    }

    const chevron = n.children.items[0];
    if (tree.nodes.items[chevron].paint_extra == .icon) {
        if (mgr.findByNode(node_id)) |b| {
            if (b.behavior == .disclosure) {
                tree.nodes.items[chevron].paint_extra.icon.kind = if (b.behavior.disclosure.expanded) .chevron_down else .chevron_right;
            }
        }
    }
    if (n.children.items.len < 3) return;

    var visible = true;
    if (n.children.items.len >= 5) {
        const eye = n.children.items[4];
        const binding = if (tree.idOf(eye)) |id| mgr.findByNode(id) else null;
        if (binding != null and binding.?.behavior == .checkbox) {
            const own = binding.?.behavior.checkbox.checked;
            visible = own and !hasHiddenAncestorTreeItem(tree, mgr, idx);
            const eye_states: skin.States = .of(&tree.nodes.items[eye]);
            const eye_key = 64 + @as(u64, @intFromBool(own)) * 2 + @intFromBool(visible);
            if (!skin.steady(tree, eye, eye_states, eye_key)) {
                skin.open(tree, eye);
                if (tree.nodes.items[eye].paint_extra == .icon) tree.nodes.items[eye].paint_extra.icon.kind = if (own) .eye else .eye_off;
                skin.paint(tree, eye, th, .icon, if (visible) .text_main else .tree_hidden, level);
                if (!visible) skin.emphasize(tree, eye, &.{.icon});
                skin.close(tree, eye, eye_states);
                skin.settle(tree, eye, eye_key);
            }
        }
    }
    for (n.children.items[0..3], 0..) |child, i| {
        const key = 72 + @as(u64, @intFromBool(visible));
        if (skin.steady(tree, child, s, key)) continue;
        skin.open(tree, child);
        if (i == 1 and tree.nodes.items[child].paint_extra == .icon) {
            tree.nodes.items[child].paint_extra.icon.color.a = if (visible) 1.0 else 0.35;
        }
        if (i == 2 and n.children.items.len >= 5) {
            skin.paint(tree, child, th, .text, if (visible) .text_main else .tree_hidden, level);
            if (!visible) skin.emphasize(tree, child, &.{.text});
        }
        skin.close(tree, child, s);
        skin.settle(tree, child, key);
    }
}

fn hasHiddenAncestorTreeItem(tree: *const ui_core.UiTree, mgr: *ui_widgets.WidgetManager, row_idx: usize) bool {
    var cur = tree.nodes.items[row_idx].parent; // outer
    while (cur) |outer_idx| {
        const cbox_idx = tree.nodes.items[outer_idx].parent orelse break;
        const p_outer_idx = tree.nodes.items[cbox_idx].parent orelse break;
        const p_outer = &tree.nodes.items[p_outer_idx];
        if (p_outer.children.items.len >= 1) {
            const p_row_idx = p_outer.children.items[0];
            if (p_row_idx < tree.nodes.items.len) {
                const p_row = &tree.nodes.items[p_row_idx];
                if (p_row.children.items.len >= 5) {
                    if (tree.idOf(p_row.children.items[4])) |eye_nid| {
                        if (mgr.findByNode(eye_nid)) |eb| {
                            if (eb.behavior == .checkbox and !eb.behavior.checkbox.checked) return true;
                        }
                    }
                }
            }
        }
        cur = p_outer.parent;
    }
    return false;
}

/// Creates a docked tabbed panel container (`tabStrip` + one body per tab). `body` is the body of
/// the initially active tab and `bodies[i]` the body shown while tab `i` is selected.
pub fn dockPanel(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    tab_titles: []const []const u8,
    active_tab: usize,
    tag_prefix: []const u8,
    level: theme.SurfaceLevel,
) !struct { root: usize, tabs: TabStripHandles, body: usize, bodies: [16]usize } {
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .padding = 0,
            .gap = 0,
            .border_color = th.color(.group_border, level),
            .border_ref = theme.ref(.group_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
            .bg_color = th.color(.pane_body_bg, level),
            .bg_ref = theme.ref(.pane_body_bg, level),
        },
    }, .{ .part = .dock_panel, .radius = .{ .metric = .corner_radius } });
    const tabs = try tabStrip(tree, mgr, th, root, tab_titles, active_tab, tag_prefix, level);
    var bodies: [16]usize = @splat(0);
    for (0..tabs.count) |t| {
        bodies[t] = try skin.create(tree, th, root, .{
            .id = "",
            .kind = .panel,
            .style = .{
                .direction = .column,
                .width_spec = .{ .grow = 1.0 },
                .padding = 8,
                .gap = 6,
                .visible = t == active_tab,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            },
        }, .{ .part = .tab_panel });
        const binding = mgr.findByNode(tabs.tab_buttons[t].?.node).?;
        binding.behavior.tabs.panel = tree.idOf(bodies[t]).?;
    }
    return .{ .root = root, .tabs = tabs, .body = bodies[@min(active_tab, tabs.count -| 1)], .bodies = bodies };
}

/// Creates a compact on-screen `virtualKeyboard` widget. Its keys type into the text input that
/// had focus last, which keeps focus and caret; `shift` applies to the next letter.
pub fn virtualKeyboard(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    tag_prefix: []const u8,
    level: theme.SurfaceLevel,
) !usize {
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .padding = 6,
            .gap = 4,
            .bg_color = th.color(.pane_header_bg, level),
            .bg_ref = theme.ref(.pane_header_bg, level),
            .border_color = th.color(.group_border, level),
            .border_ref = theme.ref(.group_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .keyboard, .radius = .{ .metric = .corner_radius } });
    const rows = [_][]const []const u8{
        &.{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "0" },
        &.{ "Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P" },
        &.{ "A", "S", "D", "F", "G", "H", "J", "K", "L" },
        &.{ "Z", "X", "C", "V", "B", "N", "M", "<-" },
        &.{ ",", ".", "-", "_", "/", "@", ":", "(", ")", "'" },
        &.{ "shift", "space" },
    };
    var typing = KeyboardSync{};
    for (rows) |keys| {
        const r = try skin.create(tree, th, root, .{
            .id = "",
            .kind = .panel,
            .style = .{ .direction = .row, .padding = 0, .gap = 3, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
        }, .{});
        for (keys) |k| {
            const meta = try button.button(tree, mgr, th, r, .{
                .label = k,
                .width_spec = .{ .grow = 1.0 },
                .tag = tag_prefix,
                .level = level,
            });
            // A focusable key would take focus away from the field being typed into.
            tree.nodes.items[tree.resolveId(meta.node).?].focusable = false;
            typing.keys[typing.count] = .{ .node = meta.node, .label = k };
            typing.count += 1;
        }
    }
    try mgr.addSync(KeyboardSync, tree.idOf(root).?, typing, KeyboardSync.run);
    return root;
}

const KeyboardSync = struct {
    const Key = struct { node: ui_core.UiNodeId, label: []const u8 };

    keys: [49]Key = undefined,
    count: usize = 0,
    target: ?ui_core.UiNodeId = null,
    cursor: usize = 0,
    anchor: ?usize = null,
    shift: bool = false,

    fn run(self: *KeyboardSync, ctx: *const ui_widgets.SyncContext, _: ?ui_core.UiNodeId) void {
        const tree = ctx.tree;
        if (tree.focused_node) |focused| {
            const id = tree.idOf(focused).?;
            if (ctx.manager.findByNode(id)) |b| {
                if (b.behavior == .text_input) {
                    self.target = id;
                    self.cursor = tree.text_cursor;
                    self.anchor = tree.selection_anchor;
                }
            }
        }
        for (self.keys[0..self.count]) |key| {
            if (!ctx.manager.activated(key.node)) continue;
            if (std.mem.eql(u8, key.label, "shift")) {
                self.shift = !self.shift;
                continue;
            }
            self.press(ctx, key.label) catch |err| std.log.scoped(.ui_plume).warn("virtual key failed: {t}", .{err});
        }
    }

    fn press(self: *KeyboardSync, ctx: *const ui_widgets.SyncContext, label: []const u8) !void {
        const tree = ctx.tree;
        const id = self.target orelse return;
        const idx = tree.resolveId(id) orelse return;
        const b = ctx.manager.findByNode(id) orelse return;
        if (b.behavior != .text_input or tree.nodes.items[idx].disabled or !tree.isEffectivelyVisible(idx)) return;
        const field = &b.behavior.text_input;
        if (tree.focused_node != idx) {
            tree.setFocus(idx, false);
            tree.text_cursor = @min(self.cursor, tree.nodes.items[idx].text.len);
            tree.selection_anchor = self.anchor;
        }
        field.edit.pushUndo(tree.nodes.items[idx].text);
        var changed = false;
        if (std.mem.eql(u8, label, "<-")) {
            changed = try tree.handleBackspace();
        } else {
            var typed = [1]u8{if (std.mem.eql(u8, label, "space")) ' ' else std.ascii.toLower(label[0])};
            if (self.shift) typed[0] = std.ascii.toUpper(typed[0]);
            self.shift = false;
            if (field.numeric_only and !std.ascii.isDigit(typed[0]) and typed[0] != '.' and typed[0] != '-') return;
            if (field.hex_only and !std.ascii.isHex(typed[0])) return;
            changed = try tree.deleteSelection();
            if (tree.nodes.items[idx].text.len < field.max_len) changed = try tree.handleTextInput(&typed) or changed;
        }
        self.cursor = tree.text_cursor;
        self.anchor = tree.selection_anchor;
        if (changed) try ctx.manager.event_queue.push(.{ .node = id, .tag = b.tag, .payload = .{ .text_changed = {} } });
    }
};
