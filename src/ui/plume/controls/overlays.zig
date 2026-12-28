//! Menu, Select, Scrollable ListView & Modal Dialog Controls (`official.ui.plume`).

const std = @import("std");
const window = @import("window");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const sync = @import("../sync.zig");
const button = @import("button.zig");

/// Handles for a dropdown `menu` trigger + floating popup container.
pub const MenuHandles = struct {
    trigger: button.ButtonStyleMeta,
    popup: ui_core.UiNodeId,
    popup_idx: usize,
};

/// Creates a dropdown menu trigger button and its hidden floating `Popover` popup.
pub fn menu(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    label: []const u8,
    level: theme.SurfaceLevel,
) !MenuHandles {
    const trig = try button.button(tree, mgr, th, parent, .{
        .label = label,
        .variant = .normal,
        .level = level,
    });
    const trig_idx = tree.resolveId(trig.node).?;
    _ = try skin.create(tree, th, trig_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .icon_ref = theme.ref(.button_text, level),
            .position = .absolute,
            .right = 8,
            .top = 6,
            .width = 12,
            .height = 12,
            .min_height = 12,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = .{
            .icon = .{
                .kind = .chevron_down,
                .size = 10,
                .color = th.color(.button_text, level),
            },
        },
    }, .{ .part = .icon });

    const popup_idx = try skin.create(tree, th, null, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .position = .absolute,
            .layer = .overlay,
            .visible = false,
            .width = 150,
            .min_width = 140,
            .padding = 4,
            .gap = 2,
            .bg_color = th.color(.menu_bg, .floating),
            .bg_ref = theme.ref(.menu_bg, .floating),
            .border_color = th.color(.menu_border, .floating),
            .border_ref = theme.ref(.menu_border, .floating),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .menu_popup, .radius = .{ .metric = .corner_radius } });
    const popup_id = tree.idOf(popup_idx).?;
    tree.nodes.items[popup_idx].role = .menu;
    skin.setOwner(tree, popup_idx, tree.resolveId(trig.node));

    _ = try mgr.attach(trig.node, "", .{ .menu_trigger = .{ .popup_node = popup_id } });
    _ = try mgr.attach(popup_id, "", .{ .popover = .{ .anchor = trig.node } });

    return .{ .trigger = trig, .popup = popup_id, .popup_idx = popup_idx };
}

/// Everything a menu needs to add its entries.
pub const MenuBuilder = struct {
    tree: *ui_core.UiTree,
    manager: *ui_widgets.WidgetManager,
    theme: *const theme.UiTheme,
    /// Pass it to `menuItem`, `menuItemEx`, `menuSeparator` and `subMenu`.
    menu: MenuHandles,
};

/// Entries of a menu that is built when it opens.
pub const MenuContent = struct {
    /// Passed to `build`. It must stay valid while the menu exists.
    context: *anyopaque,
    build: *const fn (context: *anyopaque, builder: MenuBuilder) anyerror!void,
};

const LazyMenu = struct {
    content: MenuContent,
    theme: *const theme.UiTheme,
    trigger: button.ButtonStyleMeta,

    fn build(raw: *anyopaque, tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, popup: ui_core.UiNodeId) anyerror!void {
        const self: *LazyMenu = @ptrCast(@alignCast(raw));
        try self.content.build(self.content.context, .{
            .tree = tree,
            .manager = mgr,
            .theme = self.theme,
            .menu = .{ .trigger = self.trigger, .popup = popup, .popup_idx = tree.resolveId(popup).? },
        });
    }

    /// The manager owns the state as a hook of the popup, which has nothing to do per frame.
    fn idle(_: *LazyMenu, _: *const ui_widgets.SyncContext, _: ?ui_core.UiNodeId) void {}
};

/// Makes `content` build the entries of `mh` each time it opens, in place of entries added up front. The entries are
/// destroyed after the menu closes, so a closed menu costs one node and its entries are never out of date. It also
/// works for the handles of a `subMenu`.
pub fn setMenuContent(mgr: *ui_widgets.WidgetManager, th: *const theme.UiTheme, mh: MenuHandles, content: MenuContent) !void {
    try mgr.addSync(LazyMenu, mh.popup, .{ .content = content, .theme = th, .trigger = mh.trigger }, LazyMenu.idle);
    const binding = mgr.findByNode(mh.popup) orelse return error.InvalidNode;
    binding.behavior.popover.content = .{ .context = mgr.syncState(LazyMenu, mh.popup).?, .build = LazyMenu.build };
}

/// Appends a clickable item row to an existing `MenuHandles.popup_idx`.
pub fn menuItem(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    mh: MenuHandles,
    label: []const u8,
    tag: []const u8,
) !ui_core.UiNodeId {
    const idx = try skin.create(tree, th, mh.popup_idx, .{
        .id = "",
        .kind = .button,
        .text = label,
        .focusable = true,
        .cursor = .pointer,
        .style = .{
            .padding_edges = ui_core.Edges.xy(10, 4),
            .text_align = .left,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = th.color(.text_main, .floating),
            .text_ref = theme.ref(.text_main, .floating),
        },
    }, .{ .part = .menu_item, .min_height = .{ .metric = .row_height }, .font = .font_medium, .radius = .{ .metric = .corner_radius } });
    const nid = tree.idOf(idx).?;
    _ = try mgr.attach(nid, tag, .{ .menu_item = .{ .popup_node = mh.popup } });
    try sync.bind(mgr, th, tree, tree.idOf(idx).?, .menu_item);
    return nid;
}

/// Synchronizes menu item hover highlight and border.
pub fn syncMenuItem(tree: *ui_core.UiTree, th: *const theme.UiTheme, node_id: ui_core.UiNodeId) void {
    const idx = tree.resolveId(node_id) orelse return;
    const s: skin.States = .of(&tree.nodes.items[idx]);
    const hot = s.hovered and !s.disabled;
    if (skin.steady(tree, idx, s, 2)) return;
    skin.open(tree, idx);
    skin.paint(tree, idx, th, .bg, if (hot) .item_hover else null, .floating);
    skin.paint(tree, idx, th, .text, if (s.disabled) .item_text_disabled else .item_text, .floating);
    skin.paint(tree, idx, th, .border, if (hot) .item_border_hover else null, .floating);
    tree.nodes.items[idx].style.border_widths = @splat(if (hot) 1 else 0);
    if (s.disabled) skin.emphasize(tree, idx, &.{.text});
    skin.close(tree, idx, s);
    skin.settle(tree, idx, 2);
}

/// Tokens of a draggable scroll thumb.
pub fn scrollThumbSurface(level: theme.SurfaceLevel) sync.Surface {
    return .{ .level = level, .bg = .scrollbar_thumb, .bg_hover = .scrollbar_thumb_hover, .bg_pressed = .scrollbar_thumb_pressed };
}

/// Handles for a scrollable `listView` and its vertical scrollbar.
pub const ListViewHandles = struct {
    root: ui_core.UiNodeId,
    scroll_area: ui_core.UiNodeId,
    scroll_idx: usize,
    scrollbar: ui_core.UiNodeId,
    thumb: ui_core.UiNodeId,
};

/// Creates a scrollable list container with an attached vertical scrollbar.
pub fn listView(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    height_px: f32,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !ListViewHandles {
    const root_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .height = height_px,
            .min_height = height_px,
            .padding = 0,
            .gap = 2,
            .bg_color = th.color(.pane_body_bg, level),
            .bg_ref = theme.ref(.pane_body_bg, level),
            .border_color = th.color(.group_border, level),
            .border_ref = theme.ref(.group_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .list, .radius = .{ .metric = .corner_radius } });

    const scroll_idx = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .virtual_list,
        .scrollable = true,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = 1.0 },
            .height = height_px - 2,
            .min_height = height_px - 2,
            .padding = 4,
            .gap = 2,
            .clip_children = true,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});

    const sb_idx = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .custom,
        .cursor = .pointer,
        .style = .{
            .height = height_px - 2,
            .min_height = height_px - 2,
            .padding = 0,
            .bg_color = th.color(.scrollbar_bg, level),
            .bg_ref = theme.ref(.scrollbar_bg, level),
        },
    }, .{ .part = .scroll_track, .width = .{ .metric = .scrollbar_width } });

    const thumb_idx = try skin.create(tree, th, sb_idx, .{
        .id = "",
        .kind = .custom,
        .style = .{
            .position = .absolute,
            .left = 1,
            .top = 0,

            .height = 24,
            .min_height = 16,
            .padding = 0,
            .bg_color = th.color(.scrollbar_thumb, level),
            .bg_ref = theme.ref(.scrollbar_thumb, level),
        },
    }, .{ .part = .scroll_thumb, .width = .{ .metric = .scrollbar_width, .add = -2 }, .radius = .{ .metric = .detail_radius } });

    const root_id = tree.idOf(root_idx).?;
    const scroll_id = tree.idOf(scroll_idx).?;
    const sb_id = tree.idOf(sb_idx).?;
    const thumb_id = tree.idOf(thumb_idx).?;

    _ = try mgr.attach(scroll_id, tag, .{ .listbox = .{} });
    _ = try mgr.attach(sb_id, "", .{
        .scrollbar = .{
            .target_scroll = scroll_id,
            .thumb_node = thumb_id,
            .orientation = .vertical,
        },
    });

    try sync.bind(mgr, th, tree, thumb_id, .{ .surface = scrollThumbSurface(level) });
    return .{
        .root = root_id,
        .scroll_area = scroll_id,
        .scroll_idx = scroll_idx,
        .scrollbar = sb_id,
        .thumb = thumb_id,
    };
}

/// Appends a selectable row inside a `ListViewHandles.scroll_idx`.
pub fn listRow(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    lv: ListViewHandles,
    index: usize,
    label: []const u8,
    selected: bool,
) !ui_core.UiNodeId {
    const idx = try skin.create(tree, th, lv.scroll_idx, .{
        .id = "",
        .kind = .button,
        .text = label,
        .focusable = true,
        .cursor = .pointer,
        .style = .{
            .padding_edges = ui_core.Edges.xy(8, 4),
            .text_align = .left,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = th.color(.text_main, .higher),
            .text_ref = theme.ref(.text_main, .higher),
        },
    }, .{ .part = .list_row, .min_height = .{ .metric = .row_height }, .font = .font_medium, .radius = .{ .metric = .corner_radius } });
    tree.nodes.items[idx].selected = selected;
    const nid = tree.idOf(idx).?;
    _ = try mgr.attach(nid, "", .{
        .list_item = .{ .listbox_node = lv.scroll_area, .index = index },
    });
    try sync.bind(mgr, th, tree, tree.idOf(idx).?, .list_row);
    return nid;
}

/// Synchronizes list row selection, hover highlight, and hover border.
pub fn syncListRow(tree: *ui_core.UiTree, th: *const theme.UiTheme, row_id: ui_core.UiNodeId) void {
    const idx = tree.resolveId(row_id) orelse return;
    const level = theme.inheritedLevel(tree, idx);
    const s: skin.States = .of(&tree.nodes.items[idx]);
    if (skin.steady(tree, idx, s, 16 + @as(u64, @backingInt(level)))) return;
    skin.open(tree, idx);
    skin.paint(tree, idx, th, .bg, if (s.checked) .item_selected else if (s.hovered) .item_hover else null, level);
    skin.paint(tree, idx, th, .border, if (s.hovered) .item_border_hover else null, level);
    tree.nodes.items[idx].style.border_widths = @splat(if (s.hovered) 1 else 0);
    if (s.checked) skin.emphasize(tree, idx, &.{.bg});
    skin.close(tree, idx, s);
    skin.settle(tree, idx, 16 + @as(u64, @backingInt(level)));
}

/// Handles for a `select` (ComboBox) control.
pub const SelectHandles = struct {
    menu_handles: MenuHandles,
    selected_idx: usize = 0,
};

/// Creates a `select` dropdown displaying `options[selected_idx]` with a popup option list.
pub fn select(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    options: []const []const u8,
    selected_idx: usize,
    tag_prefix: []const u8,
    level: theme.SurfaceLevel,
) !SelectHandles {
    const initial = if (selected_idx < options.len) options[selected_idx] else "";
    const mh = try menu(tree, mgr, th, parent, initial, level);
    if (tree.resolveId(mh.trigger.node)) |ti| {
        tree.nodes.items[ti].style.text_align = .left;
    }
    var item_parent_idx = mh.popup_idx;
    if (options.len > 6) {
        tree.nodes.items[mh.popup_idx].style.direction = .row;
        tree.nodes.items[mh.popup_idx].style.height = 160;
        tree.nodes.items[mh.popup_idx].style.padding = 2;
        tree.nodes.items[mh.popup_idx].style.gap = 2;
        skin.rebase(tree, mh.popup_idx);

        item_parent_idx = try skin.create(tree, th, mh.popup_idx, .{
            .id = "",
            .kind = .panel,
            .scrollable = true,
            .style = .{
                .direction = .column,
                .width_spec = .{ .grow = 1.0 },
                .height = 154,
                .min_height = 154,
                .padding = 2,
                .gap = 2,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            },
        }, .{});
        const sb_idx = try skin.create(tree, th, mh.popup_idx, .{
            .id = "",
            .kind = .panel,
            .cursor = .pointer,
            .style = .{
                .height = 154,
                .min_height = 154,
                .padding = 0,
                .bg_color = th.color(.scrollbar_bg, .floating),
                .bg_ref = theme.ref(.scrollbar_bg, .floating),
            },
        }, .{ .part = .scroll_track, .width = .{ .metric = .scrollbar_width }, .radius = .{ .metric = .badge_radius } });
        const thumb_idx = try skin.create(tree, th, sb_idx, .{
            .id = "",
            .kind = .custom,
            .style = .{
                .position = .absolute,
                .left = 1,
                .top = 0,

                .height = 24,
                .min_height = 16,
                .padding = 0,
                .bg_color = th.color(.scrollbar_thumb, .floating),
                .bg_ref = theme.ref(.scrollbar_thumb, .floating),
            },
        }, .{ .part = .scroll_thumb, .width = .{ .metric = .scrollbar_width, .add = -2 }, .radius = .{ .metric = .detail_radius } });
        try sync.bind(mgr, th, tree, tree.idOf(thumb_idx).?, .{ .surface = scrollThumbSurface(.floating) });
        _ = try mgr.attach(tree.idOf(sb_idx).?, "", .{
            .scrollbar = .{
                .target_scroll = tree.idOf(item_parent_idx).?,
                .thumb_node = tree.idOf(thumb_idx).?,
                .orientation = .vertical,
            },
        });
    }
    if (mgr.findByNode(mh.popup)) |pb| {
        if (pb.behavior == .popover) {
            pb.behavior.popover.match_anchor_width = true;
        }
    }
    const item_mh = MenuHandles{
        .trigger = mh.trigger,
        .popup = mh.popup,
        .popup_idx = item_parent_idx,
    };
    for (options, 0..) |opt, i| {
        const item_id = try menuItem(tree, mgr, th, item_mh, opt, tag_prefix);
        if (mgr.findByNode(item_id)) |ib| {
            if (ib.behavior == .menu_item) {
                ib.behavior.menu_item.select_trigger = mh.trigger.node;
                ib.behavior.menu_item.index = i;
            }
        }
    }
    if (mgr.findByNode(mh.trigger.node)) |tb| {
        if (tb.behavior == .menu_trigger and selected_idx < options.len) {
            tb.behavior.menu_trigger.selected_index = selected_idx;
        }
    }
    return .{ .menu_handles = mh, .selected_idx = selected_idx };
}

/// Copies the option chosen by the user into `handles.selected_idx` and returns it. A choice also
/// emits `.value_index` on the trigger node, tagged with the select's `tag_prefix`.
pub fn syncSelect(mgr: *ui_widgets.WidgetManager, handles: *SelectHandles) usize {
    if (mgr.findByNode(handles.menu_handles.trigger.node)) |tb| {
        if (tb.behavior == .menu_trigger) {
            if (tb.behavior.menu_trigger.selected_index) |i| handles.selected_idx = i;
        }
    }
    return handles.selected_idx;
}

/// Handles for a modal `dialog` overlay.
pub const DialogHandles = struct {
    backdrop: ui_core.UiNodeId,
    panel: ui_core.UiNodeId,
    body: usize,
    footer: usize,
};

/// Creates a centered modal `dialog` in `UiLayer.modal`.
pub fn dialog(
    tree: *ui_core.UiTree,
    th: *const theme.UiTheme,
    title: []const u8,
    width_px: f32,
    height_px: f32,
    visible: bool,
) !DialogHandles {
    const backdrop_idx = try skin.create(tree, th, null, .{
        .surface = @as(u8, @intCast(@backingInt(@as(theme.SurfaceLevel, .floating)))) + 1,
        .id = "",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .layer = .modal,
            .visible = visible,
            .left = 0,
            .top = 0,
            .width_spec = .{ .percent = 100 },
            .height_spec = .{ .percent = 100 },
            .align_items = .center,
            .justify_content = .center,
            .bg_color = th.color(.scrim, .floating),
            .bg_ref = theme.ref(.scrim, .floating),
        },
    }, .{ .part = .dialog_scrim });

    const panel_idx = try skin.create(tree, th, backdrop_idx, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .width = width_px,
            .height = height_px,
            .padding = 0,
            .gap = 0,
            .bg_color = th.color(.dialog_bg, .floating),
            .bg_ref = theme.ref(.dialog_bg, .floating),
            .border_color = th.color(.dialog_border, .floating),
            .border_ref = theme.ref(.dialog_border, .floating),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .dialog, .radius = .{ .metric = .corner_radius } });

    const hdr = try skin.create(tree, th, panel_idx, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .padding_edges = ui_core.Edges.xy(10, 6),
            .bg_color = th.color(.dialog_header_bg, .floating),
            .bg_ref = theme.ref(.dialog_header_bg, .floating),
        },
    }, .{ .part = .dialog_header, .min_height = .{ .metric = .header_height }, .radius = .{ .metric = .corner_radius }, .corners = .top });
    if (title.len > 0) {
        _ = try skin.create(tree, th, hdr, .{
            .id = "",
            .kind = .label,
            .text = title,
            .style = .{
                .padding = 0,
                .min_height = 16,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .text_color = th.color(.text_main, .floating),
                .text_ref = theme.ref(.text_main, .floating),
            },
        }, .{ .part = .dialog_title, .font = .font_header });
    }

    const body_idx = try skin.create(tree, th, panel_idx, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = 1.0 },
            .padding = 10,
            .gap = 6,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{ .part = .dialog_body });

    const footer_idx = try skin.create(tree, th, panel_idx, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .position = .absolute,
            .left = 0,
            .bottom = 0,
            .width_spec = .{ .percent = 100 },
            .height = 38,
            .min_height = 38,
            .padding_edges = ui_core.Edges.xy(10, 6),
            .gap = 8,
            .align_items = .center,
            .justify_content = .end,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{ .part = .dialog_footer });

    tree.nodes.items[panel_idx].role = .dialog;
    return .{
        .backdrop = tree.idOf(backdrop_idx).?,
        .panel = tree.idOf(panel_idx).?,
        .body = body_idx,
        .footer = footer_idx,
    };
}

/// Attaches a lightweight hover `Tooltip` (~350ms delay, auto-flip, never steals focus) to `target_node`.
pub fn tooltip(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    target_node: ui_core.UiNodeId,
    text: []const u8,
    delay_ms: f32,
) !ui_core.UiNodeId {
    const popup_idx = try skin.create(tree, th, null, .{
        .id = "",
        .kind = .panel,
        .pickable = false,
        .style = .{
            .position = .absolute,
            .layer = .overlay,
            .visible = false,
            .padding_edges = ui_core.Edges.xy(8, 4),
            .bg_color = th.color(.tooltip_bg, .floating),
            .bg_ref = theme.ref(.tooltip_bg, .floating),
            .border_color = th.color(.tooltip_border, .floating),
            .border_ref = theme.ref(.tooltip_border, .floating),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .tooltip, .radius = .{ .metric = .corner_radius } });
    _ = try skin.create(tree, th, popup_idx, .{
        .id = "",
        .kind = .label,
        .pickable = false,
        .text = text,
        .style = .{
            .padding = 0,
            .min_height = 14,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = th.color(.tooltip_text, .floating),
            .text_ref = theme.ref(.tooltip_text, .floating),
        },
    }, .{ .part = .tooltip_text, .font = .font_small });
    const popup_id = tree.idOf(popup_idx).?;
    tree.nodes.items[popup_idx].role = .tooltip;
    skin.setOwner(tree, popup_idx, tree.resolveId(target_node));
    _ = try mgr.attach(popup_id, "", .{
        .tooltip = .{
            .target_node = target_node,
            .delay_ms = delay_ms,
        },
    });
    return popup_id;
}

/// Creates a right-click `ContextMenu` anchored at the pointer position over `target_node`.
pub fn contextMenu(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    target_node: ui_core.UiNodeId,
) !MenuHandles {
    const popup_idx = try skin.create(tree, th, null, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .position = .absolute,
            .layer = .overlay,
            .visible = false,
            .width = 160,
            .min_width = 140,
            .padding = 4,
            .gap = 2,
            .bg_color = th.color(.menu_bg, .floating),
            .bg_ref = theme.ref(.menu_bg, .floating),
            .border_color = th.color(.menu_border, .floating),
            .border_ref = theme.ref(.menu_border, .floating),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .menu_popup, .radius = .{ .metric = .corner_radius } });
    const popup_id = tree.idOf(popup_idx).?;
    tree.nodes.items[popup_idx].role = .menu;
    skin.setOwner(tree, popup_idx, tree.resolveId(target_node));
    _ = try mgr.attach(popup_id, "", .{ .popover = .{ .anchor = target_node, .context_target = target_node } });
    return .{
        .trigger = .{ .node = target_node, .variant = .normal, .level = .floating },
        .popup = popup_id,
        .popup_idx = popup_idx,
    };
}

/// Handles for a confirmation `AlertDialog` with Enter/Esc shortcuts and confirm/cancel buttons.
pub const AlertDialogHandles = struct {
    dialog: DialogHandles,
    confirm_btn: ui_core.UiNodeId,
    cancel_btn: ui_core.UiNodeId,
    dismiss_on_outside: bool = true,
    open: bool = false,
};

/// Creates a confirmation `AlertDialog` (`Delete entity?`, etc.) with destructive confirm styling.
pub fn alertDialog(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    title: []const u8,
    message: []const u8,
    confirm_label: []const u8,
    cancel_label: []const u8,
    destructive: bool,
    visible: bool,
    tag_prefix: []const u8,
) !AlertDialogHandles {
    const dlg = try dialog(tree, th, title, 300, 145, visible);
    _ = try skin.create(tree, th, dlg.body, .{
        .id = "",
        .kind = .label,
        .text = message,
        .style = .{
            .padding = 0,
            .min_height = 16,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = th.color(.text_dim, .floating),
            .text_ref = theme.ref(.text_dim, .floating),
        },
    }, .{ .part = .dialog_body, .font = .font_medium });
    const cancel_meta = try button.button(tree, mgr, th, dlg.footer, .{
        .label = cancel_label,
        .variant = .normal,
        .tag = tag_prefix,
        .level = .floating,
    });
    const confirm_meta = try button.button(tree, mgr, th, dlg.footer, .{
        .label = confirm_label,
        .variant = if (destructive) .danger else .primary,
        .tag = tag_prefix,
        .level = .floating,
    });
    return .{
        .dialog = dlg,
        .confirm_btn = confirm_meta.node,
        .cancel_btn = cancel_meta.node,
        .open = visible,
    };
}

/// Synchronizes `AlertDialog` visibility and Enter/Esc/button dismissal; returns `true` if confirmed this frame.
pub fn syncAlertDialog(
    tree: *ui_core.UiTree,
    mgr: *const ui_widgets.WidgetManager,
    input: *const window.InputService,
    ad: *AlertDialogHandles,
) bool {
    var confirmed = false;
    if (ad.open) {
        if (input.wasKeyPressed(window.KeyCode.escape)) ad.open = false;
        if (ad.dismiss_on_outside and input.wasMouseClicked(.left)) {
            if (tree.hitTest(input.mouse_x, input.mouse_y)) |hit_idx| {
                if (tree.resolveId(ad.dialog.backdrop)) |bi| {
                    if (hit_idx == bi) ad.open = false;
                }
            }
        }
        // A focused button handles `Enter` itself through its `.activate` event.
        const button_focused = if (tree.focused_node) |f| blk: {
            const fid = tree.idOf(f) orelse break :blk false;
            break :blk std.meta.eql(fid, ad.confirm_btn) or std.meta.eql(fid, ad.cancel_btn);
        } else false;
        if (!button_focused and input.wasKeyPressed(window.KeyCode.enter)) {
            ad.open = false;
            confirmed = true;
        }
        for (mgr.eventsSlice()) |ev| {
            if (ev.payload != .activate) continue;
            if (std.meta.eql(ev.node, ad.confirm_btn)) {
                ad.open = false;
                confirmed = true;
            } else if (std.meta.eql(ev.node, ad.cancel_btn)) {
                ad.open = false;
            }
        }
    }
    if (tree.resolveId(ad.dialog.backdrop)) |bi| {
        tree.setVisibility(bi, ad.open);
    }
    return confirmed;
}

/// Screen edge for `Sheet` / `Drawer`.
pub const SheetSide = enum {
    left,
    right,
    bottom,
};

/// Handles for an edge-anchored `Sheet` / `Drawer`.
pub const SheetHandles = struct {
    backdrop: ui_core.UiNodeId,
    panel: ui_core.UiNodeId,
    close_btn: ui_core.UiNodeId,
    body: usize,
    side: SheetSide = .right,
    size_px: f32 = 260.0,
    anim_t: f32 = 0.0,
    dismiss_on_outside: bool = true,
    open: bool = false,
};

/// Creates an edge-anchored `Sheet` / `Drawer` (`left`, `right`, or `bottom`).
pub fn sheet(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    side: SheetSide,
    size_px: f32,
    title: []const u8,
    visible: bool,
    tag: []const u8,
) !SheetHandles {
    const backdrop_idx = try skin.create(tree, th, null, .{
        .surface = @as(u8, @intCast(@backingInt(@as(theme.SurfaceLevel, .floating)))) + 1,
        .id = "",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .layer = .modal,
            .visible = visible,
            .left = 0,
            .top = 0,
            .width_spec = .{ .percent = 100 },
            .height_spec = .{ .percent = 100 },
            .bg_color = th.color(.scrim, .floating),
            .bg_ref = theme.ref(.scrim, .floating),
        },
    }, .{ .part = .dialog_scrim });
    const init_t: f32 = if (visible) 1.0 else 0.0;
    const offset = -size_px * (1.0 - init_t);
    const panel_idx = try skin.create(tree, th, backdrop_idx, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .position = .absolute,
            .left = if (side == .left) offset else if (side == .bottom) 0 else null,
            .right = if (side == .right) offset else null,
            .top = if (side != .bottom) 0 else null,
            .bottom = if (side == .bottom) offset else null,
            .width = if (side == .bottom) null else size_px,
            .width_spec = if (side == .bottom) .{ .percent = 100 } else .{ .auto = {} },
            .height = if (side == .bottom) size_px else null,
            .height_spec = if (side == .bottom) .{ .auto = {} } else .{ .percent = 100 },
            .padding = 0,
            .gap = 0,
            .bg_color = th.color(.dialog_bg, .floating),
            .bg_ref = theme.ref(.dialog_bg, .floating),
            .border_color = th.color(.dialog_border, .floating),
            .border_ref = theme.ref(.dialog_border, .floating),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .sheet });
    const hdr = try skin.create(tree, th, panel_idx, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .padding_edges = ui_core.Edges.xy(10, 6),
            .justify_content = .space_between,
            .align_items = .center,
            .bg_color = th.color(.dialog_header_bg, .floating),
            .bg_ref = theme.ref(.dialog_header_bg, .floating),
        },
    }, .{ .part = .dialog_header, .min_height = .{ .metric = .header_height } });
    _ = try skin.create(tree, th, hdr, .{
        .id = "",
        .kind = .label,
        .text = title,
        .style = .{
            .padding = 0,
            .min_height = 16,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = th.color(.text_main, .floating),
            .text_ref = theme.ref(.text_main, .floating),
        },
    }, .{ .part = .dialog_title, .font = .font_header });
    const close_meta = try button.button(tree, mgr, th, hdr, .{
        .label = "X",
        .variant = .normal,
        .tag = tag,
        .level = .floating,
    });
    const body = try skin.create(tree, th, panel_idx, .{
        .id = "",
        .kind = .panel,
        .scrollable = true,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = 1.0 },
            .height_spec = .{ .grow = 1.0 },
            .padding = 10,
            .gap = 6,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{ .part = .dialog_body });
    skin.setFade(tree, backdrop_idx, init_t);
    tree.nodes.items[panel_idx].role = .dialog;
    return .{
        .backdrop = tree.idOf(backdrop_idx).?,
        .panel = tree.idOf(panel_idx).?,
        .close_btn = close_meta.node,
        .body = body,
        .side = side,
        .size_px = size_px,
        .anim_t = init_t,
        .open = visible,
    };
}

/// Synchronizes `Sheet` close button and visibility immediately (headless/instant).
pub fn syncSheet(tree: *ui_core.UiTree, mgr: *const ui_widgets.WidgetManager, sh: *SheetHandles) void {
    syncSheetWithDt(tree, mgr, null, sh, 1.0);
}

/// Synchronizes `Sheet` close button, outside click, backdrop alpha, and smooth slide-in/slide-out animation.
pub fn syncSheetWithDt(tree: *ui_core.UiTree, mgr: *const ui_widgets.WidgetManager, input: ?*const window.InputService, sh: *SheetHandles, dt_s: f32) void {
    if (sh.open and sh.dismiss_on_outside) {
        if (input) |inp| {
            if (inp.wasKeyPressed(window.KeyCode.escape)) sh.open = false;
            if (inp.wasMouseClicked(.left)) {
                if (tree.hitTest(inp.mouse_x, inp.mouse_y)) |hit_idx| {
                    if (tree.resolveId(sh.backdrop)) |bi| {
                        if (hit_idx == bi) sh.open = false;
                    }
                }
            }
        }
    }
    for (mgr.eventsSlice()) |ev| {
        if (ev.payload == .activate and std.meta.eql(ev.node, sh.close_btn)) {
            sh.open = false;
        }
    }
    const speed: f32 = 6.5;
    const previous_t = sh.anim_t;
    if (sh.open) {
        sh.anim_t = @min(1.0, sh.anim_t + dt_s * speed);
    } else {
        sh.anim_t = @max(0.0, sh.anim_t - dt_s * speed);
    }
    const inv = 1.0 - sh.anim_t;
    const eased = 1.0 - inv * inv * inv;
    const vis = sh.open or sh.anim_t > 0.001;
    if (sh.anim_t != previous_t) tree.markLayoutDirty();

    if (tree.resolveId(sh.backdrop)) |bi| {
        tree.setVisibility(bi, vis);
        skin.setFade(tree, bi, eased);
    }
    if (tree.resolveId(sh.panel)) |pi| {
        const offset = -sh.size_px * (1.0 - eased);
        switch (sh.side) {
            .left => tree.nodes.items[pi].style.left = offset,
            .right => tree.nodes.items[pi].style.right = offset,
            .bottom => tree.nodes.items[pi].style.bottom = offset,
        }
    }
}

/// Visual severity for `Toast` notifications.
pub const ToastVariant = enum {
    info,
    success,
    warning,
    @"error",
};

/// Single active toast entry inside `ToastHost`.
pub const ToastEntry = struct {
    root: ui_core.UiNodeId = .{ .index = 0, .generation = 0 },
    close_btn: ui_core.UiNodeId = .{ .index = 0, .generation = 0 },
    action_btn: ?ui_core.UiNodeId = null,
    remaining_ms: f32 = 3500.0,
    alive: bool = false,
    /// Push order, used to evict the oldest toast when the host is full.
    sequence: u64 = 0,
};

/// Stackable `Toast` / `Sonner` notification host anchored in `UiLayer.overlay`.
pub const ToastHost = struct {
    container: ui_core.UiNodeId,
    entries: [6]ToastEntry = @splat(.{}),
    next_sequence: u64 = 0,

    /// Creates a bottom-right overlay `ToastHost`.
    pub fn init(tree: *ui_core.UiTree) !ToastHost {
        const idx = try skin.createInherited(tree, null, .{
            .id = "",
            .kind = .panel,
            .pickable = false,
            .style = .{
                .direction = .column,
                .position = .absolute,
                .layer = .overlay,
                .right = 14,
                .bottom = 14,
                .width = 320,
                .padding = 0,
                .gap = 6,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            },
        }, .{});
        return .{ .container = tree.idOf(idx).? };
    }

    /// Pushes a new toast notification with optional quick-action button (`action_label`) and auto-dismiss timer (`duration_ms`).
    pub fn push(
        self: *ToastHost,
        tree: *ui_core.UiTree,
        mgr: *ui_widgets.WidgetManager,
        th: *const theme.UiTheme,
        variant: ToastVariant,
        message: []const u8,
        action_label: ?[]const u8,
        action_tag: []const u8,
        duration_ms: f32,
    ) !void {
        const cont_idx = tree.resolveId(self.container) orelse return;
        const border_ref = switch (variant) {
            .info => theme.ref(.focus_ring, .floating),
            .success => theme.semanticRef(.status_success, .floating),
            .warning => theme.semanticRef(.status_warning, .floating),
            .@"error" => theme.semanticRef(.status_danger, .floating),
        };
        const card_idx = try skin.create(tree, th, cont_idx, .{
            .id = "",
            .kind = .panel,
            .style = .{
                .direction = .row,
                .width_spec = .{ .percent = 100 },
                .align_items = .center,
                .padding_edges = ui_core.Edges.xy(10, 8),
                .gap = 8,
                .bg_color = th.color(.menu_bg, .floating),
                .bg_ref = theme.ref(.menu_bg, .floating),
                .border_color = th.resolveRef(border_ref).?,
                .border_ref = border_ref,
                .border_widths = .{ 1, 1, 1, 3 },
            },
        }, .{ .part = .toast, .radius = .{ .metric = .corner_radius } });
        _ = try skin.create(tree, th, card_idx, .{
            .id = "",
            .kind = .label,
            .text = message,
            .style = .{
                .width_spec = .{ .grow = 1.0 },
                .padding = 0,
                .min_height = 16,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .text_color = th.color(.text_main, .floating),
                .text_ref = theme.ref(.text_main, .floating),
            },
        }, .{ .part = .toast_text, .font = .font_medium });
        var act_id: ?ui_core.UiNodeId = null;
        if (action_label) |al| {
            const act = try button.button(tree, mgr, th, card_idx, .{
                .label = al,
                .variant = .primary,
                .tag = action_tag,
                .level = .floating,
            });
            act_id = act.node;
        }
        const cls = try button.button(tree, mgr, th, card_idx, .{
            .icon = .close_x,
            .variant = .plain,
            .tag = "",
            .level = .floating,
        });

        var target: *ToastEntry = &self.entries[0];
        for (&self.entries) |*slot| {
            if (!slot.alive) {
                target = slot;
                break;
            }
            if (slot.sequence < target.sequence) target = slot;
        }
        if (target.alive) {
            if (tree.resolveId(target.root)) |old_idx| tree.removeSubtree(old_idx);
        }
        self.next_sequence += 1;
        target.* = .{
            .root = tree.idOf(card_idx).?,
            .close_btn = cls.node,
            .action_btn = act_id,
            .remaining_ms = duration_ms,
            .alive = true,
            .sequence = self.next_sequence,
        };
    }

    /// Advances auto-dismiss timers (`dt_ms`) and hides dismissed toasts.
    pub fn update(self: *ToastHost, tree: *ui_core.UiTree, mgr: *const ui_widgets.WidgetManager, dt_ms: f32) void {
        for (&self.entries) |*slot| {
            if (!slot.alive) continue;
            var dismiss = false;
            slot.remaining_ms -= dt_ms;
            if (slot.remaining_ms <= 0.0) dismiss = true;
            for (mgr.eventsSlice()) |ev| {
                if (ev.payload == .activate and std.meta.eql(ev.node, slot.close_btn)) dismiss = true;
            }
            if (dismiss) {
                // Widget bindings of the removed nodes are pruned on the next widget frame.
                if (tree.resolveId(slot.root)) |ri| tree.removeSubtree(ri);
                slot.alive = false;
            }
        }
    }
};
