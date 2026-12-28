//! Editor layout and navigation controls: split panes, tab views, scroll areas, virtualized
//! lists, extended menus and movable dialogs.

const std = @import("std");
const graphics = @import("graphics");
const window = @import("window");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const style = @import("../style.zig");
const sync = @import("../sync.zig");
const rounded = @import("../rounded_corners.zig");
const button = @import("button.zig");
const overlays = @import("overlays.zig");
const inputs = @import("inputs.zig");

const transparent = graphics.Color{ .r = 0, .g = 0, .b = 0, .a = 0 };

/// Direction in which a `splitPane` divides its space.
pub const SplitOrientation = enum {
    /// Panes side by side with a vertical divider.
    horizontal,
    /// Panes stacked with a horizontal divider.
    vertical,
};

/// Configuration of `splitPane`.
pub const SplitPaneProps = struct {
    orientation: SplitOrientation = .horizontal,
    /// Initial share of the first pane, between 0 and 1.
    ratio: f32 = 0.5,
    /// Smallest size either pane can be dragged to.
    min_px: f32 = 64,
    tag: []const u8 = "",
};

/// Nodes of a `splitPane`. Nest split panes for more than two regions.
pub const SplitPaneHandles = struct {
    root: usize,
    first: usize,
    divider: ui_core.UiNodeId,
    second: usize,
};

fn region(tree: *ui_core.UiTree, th: *const theme.UiTheme, parent: usize, stacked: bool, weight: f32) !usize {
    return skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = if (stacked) 1.0 else weight },
            .height_spec = if (stacked) .{ .grow = weight } else null,
            .padding = 4,
            .gap = 4,
            .bg_color = transparent,
        },
    }, .{});
}

/// Creates two resizable panes. The divider drags with the pointer and moves with the arrow keys,
/// and emits `.value_f64` with the first pane's share.
pub fn splitPane(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: SplitPaneProps,
) !SplitPaneHandles {
    const stacked = props.orientation == .vertical;
    const ratio = std.math.clamp(props.ratio, 0.05, 0.95);
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = if (stacked) .column else .row,
            .width_spec = .{ .grow = 1.0 },
            .height_spec = .{ .grow = 1.0 },
            .padding = 0,
            .gap = 0,
            .bg_color = transparent,
        },
    }, .{});
    const first = try region(tree, th, root, stacked, ratio * 100);
    const divider = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .custom,
        .focusable = true,
        .cursor = if (stacked) .ns_resize else .ew_resize,
        .style = .{
            .width = if (stacked) null else 4,
            .height = if (stacked) 4 else null,
            .width_spec = if (stacked) .{ .percent = 100 } else null,
            .height_spec = if (stacked) null else .{ .percent = 100 },
            .min_height = 4,
            .padding = 0,
            .bg_color = th.color(.split_divider, .base),
            .bg_ref = theme.ref(.split_divider, .base),
        },
    }, .{ .part = .split_divider });
    const second = try region(tree, th, root, stacked, (1 - ratio) * 100);
    const divider_id = tree.idOf(divider).?;
    try sync.bind(mgr, th, tree, divider_id, .{ .surface = .{ .level = .base, .bg = .split_divider, .bg_hover = .split_divider_hover } });
    _ = try mgr.attach(divider_id, props.tag, .{ .split_handle = .{
        .before = tree.idOf(first).?,
        .after = tree.idOf(second).?,
        .stacked = stacked,
        .min_px = props.min_px,
    } });
    return .{ .root = root, .first = first, .divider = divider_id, .second = second };
}

/// Maximum number of tabs of a `tabView`.
pub const max_tabs = 16;

/// Nodes of a `tabView`; fill `panels[i]` with the content of tab `i`.
pub const TabViewHandles = struct {
    root: usize,
    list: ui_core.UiNodeId,
    tabs: [max_tabs]ui_core.UiNodeId = undefined,
    panels: [max_tabs]usize = undefined,
    count: usize = 0,

    /// Index of the selected tab.
    pub fn activeIndex(self: *const TabViewHandles, tree: *const ui_core.UiTree) usize {
        for (self.tabs[0..self.count], 0..) |id, i| {
            const idx = tree.resolveId(id) orelse continue;
            if (tree.nodes.items[idx].selected) return i;
        }
        return 0;
    }
};

/// Optional settings of `tabViewEx`.
pub const TabViewOptions = struct {
    /// The tabs run down the left side, and the up and down arrows move between them.
    vertical: bool = false,
    /// Width of the tabs of a vertical view.
    strip_width: f32 = 140,
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of the tabs of this view only.
    style: ?*const style.PartStyle = null,
};

/// Creates a tab strip with one content panel per tab. Selection follows clicks, `Enter`, `Space`
/// and the left and right arrows, and is reported as `.value_index` on `list`.
pub fn tabView(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    labels: []const []const u8,
    active: usize,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !TabViewHandles {
    return tabViewEx(tree, mgr, th, parent, labels, active, tag, level, .{});
}

/// `tabView` with an orientation and styles.
pub fn tabViewEx(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    labels: []const []const u8,
    active: usize,
    tag: []const u8,
    level: theme.SurfaceLevel,
    opts: TabViewOptions,
) !TabViewHandles {
    if (labels.len > max_tabs) return error.TooManyItems;
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = if (opts.vertical) .row else .column,
            .width_spec = .{ .grow = 1.0 },
            .padding = 0,
            .gap = 0,
            .bg_color = th.color(.pane_body_bg, level),
            .bg_ref = theme.ref(.pane_body_bg, level),
        },
    }, .{ .part = .tab_panel });
    const strip = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = if (opts.vertical) .column else .row,
            .width = if (opts.vertical) opts.strip_width else null,
            .padding = 0,
            .gap = 1,
            .bg_color = th.color(.tab_strip_bg, level),
            .bg_ref = theme.ref(.tab_strip_bg, level),
        },
    }, .{ .part = .tab_strip, .min_height = .{ .metric = .row_height } });
    tree.nodes.items[strip].role = .tab_list;
    var handles = TabViewHandles{ .root = root, .list = tree.idOf(strip).? };
    for (labels, 0..) |label, i| {
        const meta = try button.button(tree, mgr, th, strip, .{
            .label = label,
            .level = level,
            .tag = tag,
            .width_spec = if (opts.vertical) .{ .percent = 100 } else null,
            .class = opts.class,
            .style = opts.style,
        });
        const panel = try skin.create(tree, th, root, .{
            .id = "",
            .kind = .panel,
            .style = .{
                .direction = .column,
                .width_spec = .{ .grow = 1.0 },
                .padding = 8,
                .gap = 6,
                .visible = i == active,
                .bg_color = transparent,
            },
        }, .{ .part = .tab_panel });
        const idx = tree.resolveId(meta.node).?;
        tree.nodes.items[idx].selected = i == active;
        if (opts.vertical) tree.nodes.items[idx].style.text_align = .left;
        _ = try mgr.attach(meta.node, tag, .{ .tabs = .{ .active_tab = i, .list = handles.list, .panel = tree.idOf(panel).?, .vertical = opts.vertical } });
        try sync.bind(mgr, th, tree, meta.node, .{ .tab = meta });
        handles.tabs[i] = meta.node;
        handles.panels[i] = panel;
        handles.count += 1;
    }
    return handles;
}

/// Appends a close button to tab `index`. Clicking it, middle-clicking the tab or pressing
/// `Delete` while the tab is focused emits `.close_requested` on the tab; answer with `closeTab`.
pub fn addTabCloseButton(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    handles: *const TabViewHandles,
    index: usize,
) !ui_core.UiNodeId {
    if (index >= handles.count) return error.InvalidNode;
    const tab = tree.resolveId(handles.tabs[index]) orelse return error.InvalidNode;
    const meta = try button.button(tree, mgr, th, tab, .{ .icon = .close_x, .variant = .plain });
    const close = tree.resolveId(meta.node).?;
    tree.nodes.items[close].style.position = .absolute;
    tree.nodes.items[close].style.right = 2;
    tree.nodes.items[close].style.top = 2;
    tree.nodes.items[close].style.width = 18;
    tree.nodes.items[close].style.height = 18;
    tree.nodes.items[close].style.min_height = 18;
    tree.nodes.items[close].style.min_width = 18;
    tree.nodes.items[tab].style.padding_edges = .{ .left = 10, .right = 26, .top = 4, .bottom = 4 };
    tree.nodes.items[tab].style.fit_text = true;
    skin.rebase(tree, close);
    skin.rebase(tree, tab);
    try mgr.addSync(CloseSync, meta.node, .{ .tab = handles.tabs[index] }, CloseSync.run);
    return meta.node;
}

const CloseSync = struct {
    tab: ui_core.UiNodeId,

    fn run(self: *CloseSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const tree = ctx.tree;
        const tab = tree.resolveId(self.tab) orelse return;
        var wanted = ctx.manager.activated(node.?);
        if (ctx.input.wasMouseClicked(.middle)) {
            if (tree.hitTest(ctx.input.mouse_x, ctx.input.mouse_y)) |hit| wanted = wanted or tree.isInSubtree(hit, tab);
        }
        if (tree.focused_node == tab and ctx.input.wasKeyPressed(window.KeyCode.delete)) wanted = true;
        if (!wanted) return;
        const b = ctx.manager.findByNode(self.tab) orelse return;
        ctx.manager.event_queue.push(.{ .node = self.tab, .tag = b.tag, .payload = .{ .close_requested = {} } }) catch {};
    }
};

/// Removes tab `index` and its panel, selecting a neighbour when it was the active one.
pub fn closeTab(tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, handles: *TabViewHandles, index: usize) !void {
    if (index >= handles.count) return error.InvalidNode;
    const was_active = handles.activeIndex(tree) == index;
    if (tree.resolveId(handles.tabs[index])) |tab| tree.removeSubtree(tab);
    tree.removeSubtree(handles.panels[index]);
    std.mem.copyForwards(ui_core.UiNodeId, handles.tabs[index .. handles.count - 1], handles.tabs[index + 1 .. handles.count]);
    std.mem.copyForwards(usize, handles.panels[index .. handles.count - 1], handles.panels[index + 1 .. handles.count]);
    handles.count -= 1;
    for (handles.tabs[0..handles.count], 0..) |id, i| {
        const b = mgr.findByNode(id) orelse continue;
        if (b.behavior == .tabs) b.behavior.tabs.active_tab = i;
    }
    if (was_active and handles.count > 0) try mgr.selectTab(tree, handles.tabs[@min(index, handles.count - 1)]);
}

/// Shows a short text such as a count at the right of tab `index` and returns its label node.
pub fn addTabBadge(
    tree: *ui_core.UiTree,
    th: *const theme.UiTheme,
    handles: *const TabViewHandles,
    index: usize,
    text: []const u8,
) !usize {
    if (index >= handles.count) return error.InvalidNode;
    const tab = tree.resolveId(handles.tabs[index]) orelse return error.InvalidNode;
    var closable = false;
    for (tree.nodes.items[tab].children.items) |c| closable = closable or tree.nodes.items[c].kind == .button;
    const right: f32 = if (closable) 22 else 4;
    tree.nodes.items[tab].style.padding_edges = .{ .left = 10, .right = right + 30, .top = 4, .bottom = 4 };
    tree.nodes.items[tab].style.fit_text = true;
    skin.rebase(tree, tab);
    return skin.create(tree, th, tab, .{
        .id = "",
        .kind = .label,
        .pickable = false,
        .text = text,
        .style = .{ .position = .absolute, .right = right, .top = 4, .width = 28, .height = 14, .min_height = 14, .padding = 0, .text_align = .center, .bg_color = transparent, .text_color = th.color(.text_dim, .base), .text_ref = theme.ref(.text_dim, .base) },
    }, .{ .part = .tab_badge, .font = .font_small });
}

const ReorderSync = struct {
    dragged: ?ui_core.UiNodeId = null,

    fn run(self: *ReorderSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const tree = ctx.tree;
        const input = ctx.input;
        const list = tree.resolveId(node.?) orelse return;
        const children = tree.nodes.items[list].children.items;
        if (input.wasMouseClicked(.left)) {
            self.dragged = null;
            const hit = tree.hitTest(input.mouse_x, input.mouse_y) orelse return;
            for (children) |c| {
                // Presses on the close button must not start a drag.
                if (hit == c) self.dragged = tree.idOf(c);
            }
            return;
        }
        if (!input.isMouseDown(.left)) {
            self.dragged = null;
            return;
        }
        const dragged = tree.resolveId(self.dragged orelse return) orelse return;
        const from = std.mem.indexOfScalar(usize, children, dragged) orelse return;
        for (children, 0..) |c, to| {
            if (to == from) continue;
            const r = tree.nodes.items[c].layout;
            const at, const start, const size = if (tree.nodes.items[list].style.direction == .column)
                .{ input.mouse_y, r.y, r.height }
            else
                .{ input.mouse_x, r.x, r.width };
            // Swap once the pointer passes the middle of a neighbour.
            const passed = if (to > from) at > start + size / 2 else at < start + size / 2;
            const inside = at >= start and at < start + size;
            if (!passed or !inside) continue;
            const items = tree.nodes.items[list].children.items;
            if (to > from) {
                std.mem.copyForwards(usize, items[from..to], items[from + 1 .. to + 1]);
            } else {
                std.mem.copyBackwards(usize, items[to + 1 .. from + 1], items[to..from]);
            }
            items[to] = dragged;
            tree.markLayoutDirty();
            return;
        }
    }
};

/// Lets the user reorder the tabs by dragging them. Indices in `handles` do not change; read the
/// visible order with `tabOrder`.
pub fn enableTabReorder(mgr: *ui_widgets.WidgetManager, handles: *const TabViewHandles) !void {
    try mgr.addSync(ReorderSync, handles.list, .{}, ReorderSync.run);
}

/// Writes the indices of the tabs from left to right, or from the top down, into `out` and returns them.
pub fn tabOrder(tree: *const ui_core.UiTree, handles: *const TabViewHandles, out: *[max_tabs]usize) []usize {
    var n: usize = 0;
    const list = tree.resolveId(handles.list) orelse return out[0..0];
    for (tree.nodes.items[list].children.items) |c| {
        for (handles.tabs[0..handles.count], 0..) |id, i| {
            if (tree.resolveId(id) != c) continue;
            out[n] = i;
            n += 1;
        }
    }
    return out[0..n];
}

/// Adds a grip to the bottom-right corner of `dialog` that resizes it, down to `min`.
pub fn makeResizable(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    dialog: overlays.DialogHandles,
    min: [2]f32,
) !ui_core.UiNodeId {
    const panel = tree.resolveId(dialog.panel) orelse return error.InvalidNode;
    const grip = try skin.create(tree, th, panel, .{
        .id = "",
        .kind = .custom,
        .focusable = true,
        .cursor = .nwse_resize,
        .style = .{ .position = .absolute, .right = 1, .bottom = 1, .width = 10, .height = 10, .min_height = 10, .padding = 0, .bg_color = th.color(.scrollbar_thumb, .floating), .bg_ref = theme.ref(.scrollbar_thumb, .floating) },
    }, .{ .part = .icon });
    const id = tree.idOf(grip).?;
    _ = try mgr.attach(id, "", .{ .resize_handle = .{ .target = dialog.panel, .min = min } });
    return id;
}

/// Allows selecting several rows of a `listView` with `Ctrl` and `Shift`.
pub fn setMultiSelect(mgr: *ui_widgets.WidgetManager, list: overlays.ListViewHandles) !void {
    const b = mgr.findByNode(list.scroll_area) orelse return error.InvalidNode;
    if (b.behavior != .listbox) return error.InvalidNode;
    b.behavior.listbox.multiple = true;
}

/// Writes the indices of the selected rows of a `listView`, ascending, and returns them.
pub fn selectedRows(
    tree: *const ui_core.UiTree,
    mgr: *const ui_widgets.WidgetManager,
    list: overlays.ListViewHandles,
    out: []usize,
) []usize {
    var n: usize = 0;
    for (mgr.bindings.items) |b| {
        if (b.behavior != .list_item or !std.meta.eql(b.behavior.list_item.listbox_node, list.scroll_area)) continue;
        const idx = tree.resolveId(b.node) orelse continue;
        if (!tree.nodes.items[idx].selected or n >= out.len) continue;
        out[n] = b.behavior.list_item.index;
        n += 1;
    }
    std.mem.sort(usize, out[0..n], {}, std.sort.asc(usize));
    return out[0..n];
}

/// Creates a vertically scrolling region with a draggable scrollbar. Add children to `content`.
pub fn scrollArea(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    height_px: f32,
    level: theme.SurfaceLevel,
) !struct { root: usize, content: usize, scrollbar: ui_core.UiNodeId } {
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .width_spec = .{ .grow = 1.0 },
            .height = height_px,
            .padding = 0,
            .gap = 2,
            .bg_color = transparent,
        },
    }, .{});
    const content = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .panel,
        .scrollable = true,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = 1.0 },
            .height = height_px,
            .padding = 0,
            .gap = 2,
            .bg_color = transparent,
        },
    }, .{});
    const track = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .custom,
        .style = .{
            .height = height_px,
            .padding = 0,
            .bg_color = th.color(.scrollbar_bg, level),
            .bg_ref = theme.ref(.scrollbar_bg, level),
        },
    }, .{ .part = .scroll_track, .width = .{ .metric = .scrollbar_width }, .radius = .{ .metric = .detail_radius } });
    const thumb = try skin.create(tree, th, track, .{
        .id = "",
        .kind = .custom,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .height = 24,
            .min_height = 16,
            .padding = 0,
            .bg_color = th.color(.scrollbar_thumb, level),
            .bg_ref = theme.ref(.scrollbar_thumb, level),
        },
    }, .{ .part = .scroll_thumb, .width = .{ .metric = .scrollbar_width }, .radius = .{ .metric = .detail_radius } });
    try sync.bind(mgr, th, tree, tree.idOf(thumb).?, .{ .surface = overlays.scrollThumbSurface(level) });
    const track_id = tree.idOf(track).?;
    _ = try mgr.attach(track_id, "", .{ .scrollbar = .{ .target_scroll = tree.idOf(content).?, .thumb_node = tree.idOf(thumb).? } });
    return .{ .root = root, .content = content, .scrollbar = track_id };
}

/// Writes the content of row `index` into the label node `row`.
pub const RowFn = *const fn (context: ?*anyopaque, tree: *ui_core.UiTree, row: usize, index: usize) void;

/// Configuration of `virtualList`.
pub const VirtualListProps = struct {
    count: usize,
    row_height: f32 = 22,
    height: f32 = 200,
    level: theme.SurfaceLevel = .higher,
    context: ?*anyopaque = null,
    fill: RowFn,
};

/// Handle of a `virtualList`.
pub const VirtualList = struct {
    node: ui_core.UiNodeId,

    /// Changes the number of items and refreshes the visible rows.
    pub fn setCount(self: VirtualList, mgr: *ui_widgets.WidgetManager, count: usize) void {
        const state = mgr.syncState(VirtualState, self.node) orelse return;
        state.count = count;
        state.dirty = true;
    }

    /// Rewrites the visible rows after the underlying data changed.
    pub fn refresh(self: VirtualList, mgr: *ui_widgets.WidgetManager) void {
        const state = mgr.syncState(VirtualState, self.node) orelse return;
        state.dirty = true;
    }
};

const max_pool = 64;

const VirtualState = struct {
    props: VirtualListProps,
    count: usize,
    pool: usize,
    first: usize = 0,
    dirty: bool = true,

    fn run(self: *VirtualState, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const idx = ctx.tree.resolveId(node.?) orelse return;
        const list = &ctx.tree.nodes.items[idx];
        const max_first = self.count -| (self.pool -| 1);
        const first = @min(max_first, @as(usize, @intFromFloat(@max(0, list.scroll_y / self.props.row_height))));
        if (!self.dirty and first == self.first) return;
        self.first = first;
        self.dirty = false;
        const children = list.children.items;
        if (children.len != self.pool + 2) return;
        const shown = @min(self.pool, self.count - first);
        const above = @as(f32, @floatFromInt(first)) * self.props.row_height;
        const below = @as(f32, @floatFromInt(self.count - first - shown)) * self.props.row_height;
        ctx.tree.nodes.items[children[0]].style.height = above;
        ctx.tree.nodes.items[children[self.pool + 1]].style.height = below;
        for (0..self.pool) |i| {
            const row_idx = ctx.tree.nodes.items[idx].children.items[1 + i];
            ctx.tree.setVisibility(row_idx, i < shown);
            if (i < shown) self.props.fill(self.props.context, ctx.tree, row_idx, first + i);
        }
        ctx.tree.markLayoutDirty();
    }
};

/// Creates a scrolling list that only materializes the rows in view, for large data sets.
pub fn virtualList(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: VirtualListProps,
) !VirtualList {
    const list = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .scrollable = true,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = 1.0 },
            .height = props.height,
            .padding = 0,
            .gap = 0,
            .bg_color = th.color(.pane_body_bg, props.level),
            .bg_ref = theme.ref(.pane_body_bg, props.level),
        },
    }, .{ .part = .list });
    tree.nodes.items[list].role = .list;
    const pool = @min(max_pool, @as(usize, @intFromFloat(@ceil(props.height / @max(1, props.row_height)))) + 2);
    for (0..pool + 2) |i| {
        const spacer = i == 0 or i == pool + 1;
        _ = try skin.create(tree, th, list, .{
            .id = "",
            .kind = if (spacer) .panel else .label,
            .style = .{
                .height = if (spacer) 0 else props.row_height,
                .min_height = 0,
                .padding = 0,
                .padding_edges = if (spacer) null else ui_core.Edges.xy(6, 0),
                .bg_color = transparent,
                .text_color = th.color(.text_main, props.level),
                .text_ref = theme.ref(.text_main, props.level),
            },
        }, .{ .part = .list_row, .font = .font_small });
    }
    const id = tree.idOf(list).?;
    try mgr.addSync(VirtualState, id, .{ .props = props, .count = props.count, .pool = pool }, VirtualState.run);
    return .{ .node = id };
}

/// Looks of the parts of a menu entry.
pub const MenuItemStyle = struct {
    row: ?*const style.PartStyle = null,
    mark: ?*const style.PartStyle = null,
    shortcut: ?*const style.PartStyle = null,
};

/// Appearance and behavior of an extended menu entry.
pub const MenuItemProps = struct {
    label: []const u8,
    tag: []const u8 = "",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this widget only.
    style: MenuItemStyle = .{},
    /// Accelerator shown at the right edge, such as `Ctrl+S`. The application handles the key.
    shortcut: []const u8 = "",
    disabled: bool = false,
    kind: enum { action, checkbox, radio } = .action,
    checked: bool = false,
    /// Radio items with the same non-zero group are exclusive.
    radio_group: u32 = 0,
};

const MarkSync = struct {
    mark: ui_core.UiNodeId,

    fn run(self: *MarkSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const idx = ctx.tree.resolveId(node.?) orelse return;
        const mark = ctx.tree.resolveId(self.mark) orelse return;
        ctx.tree.setVisibility(mark, ctx.tree.nodes.items[idx].checked);
    }
};

const shortcut_width = 56;

/// Appends a menu entry that can be disabled, checkable or show a shortcut.
pub fn menuItemEx(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    mh: overlays.MenuHandles,
    props: MenuItemProps,
) !ui_core.UiNodeId {
    const id = try overlays.menuItem(tree, mgr, th, mh, props.label, props.tag);
    const idx = tree.resolveId(id).?;
    tree.nodes.items[idx].disabled = props.disabled;
    tree.nodes.items[idx].checked = props.checked;
    const item = &mgr.findByNode(id).?.behavior.menu_item;
    item.check = switch (props.kind) {
        .action => .none,
        .checkbox => .checkbox,
        .radio => .radio,
    };
    item.radio_group = props.radio_group;
    if (props.kind != .action) {
        const mark = try skin.create(tree, th, idx, .{
            .id = "",
            .kind = .custom,
            .pickable = false,
            .style = .{ .position = .absolute, .right = 8, .top = 5, .width = 12, .height = 12, .min_height = 12, .padding = 0, .visible = props.checked, .bg_color = transparent, .icon_ref = theme.ref(.text_accent, .floating) },
            .paint_extra = .{ .icon = .{ .kind = .check, .size = 11, .color = th.color(.text_accent, .floating) } },
        }, .{ .part = .menu_mark });
        if (props.style.mark) |value| try skin.setStyle(tree, tree.idOf(mark).?, value.*);
        try mgr.addSync(MarkSync, id, .{ .mark = tree.idOf(mark).? }, MarkSync.run);
    }
    if (props.shortcut.len > 0) {
        const shortcut = try skin.create(tree, th, idx, .{
            .id = "",
            .kind = .label,
            .pickable = false,
            .text = props.shortcut,
            .style = .{ .position = .absolute, .right = if (props.kind == .action) 8 else 26, .top = 5, .width = shortcut_width, .height = 14, .text_align = .right, .padding = 0, .min_height = 14, .bg_color = transparent, .text_color = th.color(.text_dim, .floating), .text_ref = theme.ref(.text_dim, .floating) },
        }, .{ .part = .menu_shortcut, .font = .font_small });
        if (props.style.shortcut) |value| try skin.setStyle(tree, tree.idOf(shortcut).?, value.*);
    }
    try skin.dress(tree, idx, props.class, &.{.{ idx, props.style.row }});
    return id;
}

/// Appends a horizontal separator to a menu.
pub fn menuSeparator(tree: *ui_core.UiTree, th: *const theme.UiTheme, mh: overlays.MenuHandles) !void {
    _ = try skin.create(tree, th, mh.popup_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{ .height = 1, .min_height = 1, .width_spec = .{ .percent = 100 }, .padding = 0, .bg_color = th.color(.menu_border, .floating), .bg_ref = theme.ref(.menu_border, .floating) },
    }, .{ .part = .menu_separator });
}

/// Appends an entry that opens a nested menu to the side. Add items to the returned handles.
pub fn subMenu(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    mh: overlays.MenuHandles,
    label: []const u8,
) !overlays.MenuHandles {
    const child = try overlays.menu(tree, mgr, th, mh.popup_idx, label, .floating);
    mgr.findByNode(child.trigger.node).?.behavior.menu_trigger.submenu_of = mh.popup;
    mgr.findByNode(child.popup).?.behavior.popover.placement.side = .right;
    const trigger = tree.resolveId(child.trigger.node).?;
    // Look like the sibling entries rather than like a standalone button.
    tree.nodes.items[trigger].style.text_align = .left;
    try sync.bind(mgr, th, tree, child.trigger.node, .menu_item);
    skin.setPart(tree, trigger, .menu_item);
    for (tree.nodes.items[trigger].children.items) |c| {
        if (tree.nodes.items[c].paint_extra == .icon) tree.nodes.items[c].paint_extra.icon.kind = .chevron_right;
    }
    return child;
}

/// Lets the user drag `dialog` around by its title bar.
pub fn makeMovable(tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, dialog: overlays.DialogHandles) !void {
    const panel = tree.resolveId(dialog.panel) orelse return error.InvalidNode;
    if (tree.nodes.items[panel].children.items.len == 0) return error.InvalidNode;
    const header = tree.idOf(tree.nodes.items[panel].children.items[0]).?;
    tree.nodes.items[tree.resolveId(header).?].cursor = .pointer;
    _ = try mgr.attach(header, "", .{ .move_handle = .{ .target = dialog.panel } });
}

/// Nodes of a `searchInput`.
pub const SearchInputHandles = struct {
    root: usize,
    input: ui_core.UiNodeId,
    clear: ui_core.UiNodeId,
};

const ClearSync = struct {
    input: ui_core.UiNodeId,

    fn run(self: *ClearSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const idx = ctx.tree.resolveId(node.?) orelse return;
        const input = ctx.tree.resolveId(self.input) orelse return;
        if (ctx.manager.activated(node.?)) {
            ctx.tree.setNodeText(input, "") catch return;
            ctx.tree.setFocus(input, false);
            if (ctx.manager.findByNode(self.input)) |b| {
                ctx.manager.event_queue.push(.{ .node = self.input, .tag = b.tag, .payload = .{ .text_changed = {} } }) catch {};
            }
        }
        ctx.tree.setVisibility(idx, ctx.tree.nodes.items[input].text.len > 0);
    }
};

/// Creates a text field with a search icon and a button that clears it.
pub fn searchInput(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    placeholder: []const u8,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !SearchInputHandles {
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{ .direction = .row, .align_items = .center, .padding = 0, .gap = 4, .bg_color = transparent },
    }, .{});
    _ = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{ .width = 14, .height = 14, .min_height = 14, .padding = 0, .bg_color = transparent, .icon_ref = theme.ref(.text_dim, level) },
        .paint_extra = .{ .icon = .{ .kind = .search, .size = 13, .color = th.color(.text_dim, level) } },
    }, .{ .part = .icon });
    const field = try inputs.textInput(tree, mgr, th, root, .{ .placeholder = placeholder, .tag = tag, .level = level, .width_spec = .{ .grow = 1.0 } });
    const clear = try button.button(tree, mgr, th, root, .{ .icon = .close_x, .variant = .plain, .level = level });
    const clear_idx = tree.resolveId(clear.node).?;
    tree.nodes.items[clear_idx].style.width = th.metrics.row_height;
    skin.rebase(tree, clear_idx);
    tree.setVisibility(clear_idx, false);
    try mgr.addSync(ClearSync, clear.node, .{ .input = field }, ClearSync.run);
    return .{ .root = root, .input = field, .clear = clear.node };
}
