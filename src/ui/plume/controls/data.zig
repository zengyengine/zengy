//! Customizable Sortable Data Table / DataGrid (`official.ui.plume`).

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const overlays = @import("overlays.zig");
const sync = @import("../sync.zig");
const style = @import("../style.zig");
const rounded = @import("../rounded_corners.zig");

/// Column definition for `table`.
pub const TableColumn = struct {
    header: []const u8,
    width: ?f32 = null,
    flex: f32 = 1.0,
    text_align: ui_core.TextAlign = .left,
};

/// Looks of the parts of a `table`.
pub const TableStyle = struct {
    frame: ?*const style.PartStyle = null,
    header: ?*const style.PartStyle = null,
    header_cell: ?*const style.PartStyle = null,
    row: ?*const style.PartStyle = null,
    cell: ?*const style.PartStyle = null,
};

/// Customization options for `table`.
pub const TableOptions = struct {
    striped: bool = true,
    row_dividers: bool = true,
    hover_highlight: bool = true,
    selectable: bool = true,
    show_scrollbar: bool = true,
    row_height: f32 = 24.0,
    body_height: f32 = 100.0,
    level: theme.SurfaceLevel = .base,
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this table only.
    style: TableStyle = .{},
};

/// Columns a `table` can hold.
pub const max_columns = 16;
/// Rows a `table` can hold; larger data sets belong in a virtualized list.
pub const max_rows = 128;

/// Handles for a sortable, scrollable, customizable `Table` / `DataGrid` (up to 8 columns, 32 rows).
pub const TableHandles = struct {
    root: usize,
    scroll_idx: usize,
    header_btns: [max_columns]?ui_core.UiNodeId = @splat(null),
    row_nodes: [max_rows]?ui_core.UiNodeId = @splat(null),
    cell_nodes: [max_rows][max_columns]?ui_core.UiNodeId = @splat(@as([max_columns]?ui_core.UiNodeId, @splat(null))),
    col_count: usize = 0,
    row_count: usize = 0,
    sort_col: ?usize = null,
    sort_asc: bool = true,
    selected_row: ?usize = null,
    opts: TableOptions = .{},
};

/// Creates a customizable `Table` / `DataGrid` with sortable headers, row hover/selection, and optional scrollbar.
pub fn table(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    columns: []const TableColumn,
    rows: []const []const []const u8,
    opts: TableOptions,
    tag: []const u8,
) !TableHandles {
    if (columns.len > max_columns) return error.TooManyColumns;
    if (rows.len > max_rows) return error.TooManyRows;
    const level = opts.level;
    const hdr_lvl: theme.SurfaceLevel = if (level == .base) .higher else .highest;
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .padding = 0,
            .gap = 0,
            .bg_color = th.color(.pane_body_bg, level),
            .bg_ref = theme.ref(.pane_body_bg, level),
            .border_color = th.color(.group_border, level),
            .border_ref = theme.ref(.group_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .table, .radius = .{ .metric = .corner_radius } });
    const hdr_row = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .padding_edges = ui_core.Edges.xy(6, 2),
            .gap = 6,
            .align_items = .center,
            .bg_color = th.color(.subpane_header_bg, hdr_lvl),
            .bg_ref = theme.ref(.subpane_header_bg, hdr_lvl),
            .border_color = th.color(.group_border, level),
            .border_ref = theme.ref(.group_border, level),
            .border_widths = .{ 0, 0, 1, 0 },
        },
    }, .{ .part = .table_header, .min_height = .{ .metric = .row_height, .add = 2 } });

    var handles = TableHandles{
        .root = root,
        .scroll_idx = 0,
        .col_count = columns.len,
        .row_count = rows.len,
        .opts = opts,
    };
    for (0..handles.col_count) |ci| {
        const col = columns[ci];
        const hb = try skin.create(tree, th, hdr_row, .{
            .id = "",
            .kind = .button,
            .text = col.header,
            .focusable = true,
            .cursor = .pointer,
            .style = .{
                .width = col.width,
                .width_spec = if (col.width == null) .{ .grow = col.flex } else .{ .auto = {} },
                .min_height = 20,
                .padding_edges = ui_core.Edges.xy(4, 2),
                .text_align = col.text_align,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .text_color = th.color(.text_main, hdr_lvl),
                .text_ref = theme.ref(.text_main, hdr_lvl),
            },
        }, .{ .part = .table_header_cell, .font = .font_small });
        const hid = tree.idOf(hb).?;
        handles.header_btns[ci] = hid;
        _ = try mgr.attach(hid, tag, .{ .button = .{} });
    }

    const body_wrap = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .height = opts.body_height,
            .min_height = opts.body_height,
            .padding = 0,
            .gap = 2,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});

    const scroll_idx = try skin.create(tree, th, body_wrap, .{
        .id = "",
        .kind = .panel,
        .scrollable = true,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = 1.0 },
            .height = opts.body_height,
            .min_height = opts.body_height,
            .padding = 2,
            .gap = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});
    handles.scroll_idx = scroll_idx;

    if (opts.show_scrollbar) {
        const sb_idx = try skin.create(tree, th, body_wrap, .{
            .id = "",
            .kind = .custom,
            .cursor = .pointer,
            .style = .{
                .height = opts.body_height,
                .min_height = opts.body_height,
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
        try sync.bind(mgr, th, tree, tree.idOf(thumb_idx).?, .{ .surface = overlays.scrollThumbSurface(level) });
        _ = try mgr.attach(tree.idOf(sb_idx).?, "", .{
            .scrollbar = .{
                .target_scroll = tree.idOf(scroll_idx).?,
                .thumb_node = tree.idOf(thumb_idx).?,
                .orientation = .vertical,
            },
        });
    }

    for (0..handles.row_count) |ri| {
        const r_idx = try skin.create(tree, th, scroll_idx, .{
            .id = "",
            .kind = if (opts.selectable) .button else .panel,
            .focusable = opts.selectable,
            .cursor = if (opts.selectable) .pointer else .default,
            .style = .{
                .direction = .row,
                .min_height = opts.row_height,
                .padding_edges = ui_core.Edges.xy(6, 2),
                .gap = 6,
                .align_items = .center,
                .bg_color = if (opts.striped and ri % 2 == 1) th.color(.table_row_striped, level) else .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .bg_ref = if (opts.striped and ri % 2 == 1) theme.ref(.table_row_striped, level) else 0,
                .border_color = if (opts.row_dividers) th.color(.group_border, level) else .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .border_ref = if (opts.row_dividers) theme.ref(.group_border, level) else 0,
                .border_widths = if (opts.row_dividers) .{ 0, 0, 1, 0 } else .{ 0, 0, 0, 0 },
            },
        }, .{ .part = .table_row });
        const rid = tree.idOf(r_idx).?;
        handles.row_nodes[ri] = rid;
        if (opts.selectable) {
            _ = try mgr.attach(rid, tag, .{ .button = .{} });
        }
        for (0..handles.col_count) |ci| {
            const col = columns[ci];
            const txt = if (ci < rows[ri].len) rows[ri][ci] else "";
            const c_idx = try skin.create(tree, th, r_idx, .{
                .id = "",
                .kind = .label,
                .pickable = false,
                .text = txt,
                .style = .{
                    .width = col.width,
                    .width_spec = if (col.width == null) .{ .grow = col.flex } else .{ .auto = {} },
                    .min_height = opts.row_height - 4,
                    .padding_edges = ui_core.Edges.xy(4, 1),
                    .text_align = col.text_align,
                    .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                    .text_color = th.color(.text_main, level),
                    .text_ref = theme.ref(.text_main, level),
                },
            }, .{ .part = .table_cell, .font = .font_small });
            handles.cell_nodes[ri][ci] = tree.idOf(c_idx).?;
        }
    }
    try skin.dress(tree, root, opts.class, &.{ .{ root, opts.style.frame }, .{ hdr_row, opts.style.header } });
    if (opts.style.header_cell) |value| _ = try skin.setPartStyle(tree, root, .table_header_cell, value.*);
    if (opts.style.row) |value| _ = try skin.setPartStyle(tree, root, .table_row, value.*);
    if (opts.style.cell) |value| _ = try skin.setPartStyle(tree, root, .table_cell, value.*);
    return handles;
}

/// Handles header sorting, row hover highlights, and row selection on `TableHandles`.
pub fn syncTable(tree: *ui_core.UiTree, mgr: *const ui_widgets.WidgetManager, th: *const theme.UiTheme, tbl: *TableHandles) void {
    var clicked_col: ?usize = null;
    for (mgr.eventsSlice()) |ev| {
        if (ev.payload != .activate) continue;
        for (0..tbl.col_count) |ci| {
            if (tbl.header_btns[ci]) |hid| {
                if (std.meta.eql(ev.node, hid)) clicked_col = ci;
            }
        }
        if (tbl.opts.selectable) {
            for (0..tbl.row_count) |ri| {
                if (tbl.row_nodes[ri]) |rid| {
                    if (std.meta.eql(ev.node, rid)) tbl.selected_row = ri;
                }
            }
        }
    }
    if (clicked_col) |sort_c| {
        if (tbl.sort_col == sort_c) {
            tbl.sort_asc = !tbl.sort_asc;
        } else {
            tbl.sort_col = sort_c;
            tbl.sort_asc = true;
        }
        const children = &tree.nodes.items[tbl.scroll_idx].children;
        if (children.items.len >= 2) {
            var i: usize = 0;
            while (i < tbl.row_count) : (i += 1) {
                var j: usize = 0;
                while (j + 1 < tbl.row_count - i) : (j += 1) {
                    const a_txt = cellText(tree, tbl.cell_nodes[j][sort_c]);
                    const b_txt = cellText(tree, tbl.cell_nodes[j + 1][sort_c]);
                    const ord = naturalOrder(a_txt, b_txt);
                    const swap = if (tbl.sort_asc) ord == .gt else ord == .lt;
                    if (swap) {
                        if (tbl.selected_row) |sel| {
                            if (sel == j) tbl.selected_row = j + 1 else if (sel == j + 1) tbl.selected_row = j;
                        }
                        std.mem.swap(?ui_core.UiNodeId, &tbl.row_nodes[j], &tbl.row_nodes[j + 1]);
                        std.mem.swap([max_columns]?ui_core.UiNodeId, &tbl.cell_nodes[j], &tbl.cell_nodes[j + 1]);
                        std.mem.swap(usize, &children.items[j], &children.items[j + 1]);
                    }
                }
            }
        }
        tree.markLayoutDirty();
    }

    for (0..tbl.col_count) |ci| {
        const hi = tree.resolveId(tbl.header_btns[ci] orelse continue) orelse continue;
        const sorted = tbl.sort_col == ci;
        const s: skin.States = .of(&tree.nodes.items[hi]);
        skin.open(tree, hi);
        skin.paint(tree, hi, th, .bg, if (s.hovered) .item_hover else null, .higher);
        skin.paint(tree, hi, th, .text, if (sorted) .text_accent else .text_main, .higher);
        if (sorted) skin.emphasize(tree, hi, &.{.text});
        skin.close(tree, hi, s);
    }

    // Update row selection & hover backgrounds.
    const level = tbl.opts.level;
    for (0..tbl.row_count) |ri| {
        const r_idx = tree.resolveId(tbl.row_nodes[ri] orelse continue) orelse continue;
        tree.nodes.items[r_idx].selected = tbl.selected_row == ri;
        const s: skin.States = .of(&tree.nodes.items[r_idx]);
        const key = 80 + @as(u64, @backingInt(level)) * 4 + @as(u64, @intFromBool(tbl.opts.striped and ri % 2 == 1)) * 2 + @intFromBool(tbl.opts.hover_highlight);
        if (skin.steady(tree, r_idx, s, key)) continue;
        skin.open(tree, r_idx);
        skin.paint(tree, r_idx, th, .bg, if (s.checked)
            .item_selected
        else if (tbl.opts.hover_highlight and s.hovered)
            .item_hover
        else if (tbl.opts.striped and ri % 2 == 1) .table_row_striped else null, level);
        if (s.checked) skin.emphasize(tree, r_idx, &.{.bg});
        skin.close(tree, r_idx, s);
        skin.settle(tree, r_idx, key);
    }
}

/// Compares cell texts so digit runs order by value ("2" before "10").
fn naturalOrder(a: []const u8, b: []const u8) std.math.Order {
    const fa = cellNumber(a);
    const fb = cellNumber(b);
    if (fa != null and fb != null) return std.math.order(fa.?, fb.?);
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            var ie = i;
            while (ie < a.len and std.ascii.isDigit(a[ie])) ie += 1;
            var je = j;
            while (je < b.len and std.ascii.isDigit(b[je])) je += 1;
            const na = std.mem.trimStart(u8, a[i..ie], "0");
            const nb = std.mem.trimStart(u8, b[j..je], "0");
            if (na.len != nb.len) return std.math.order(na.len, nb.len);
            const ord = std.mem.order(u8, na, nb);
            if (ord != .eq) return ord;
            i = ie;
            j = je;
            continue;
        }
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[j]);
        if (ca != cb) return std.math.order(ca, cb);
        i += 1;
        j += 1;
    }
    return std.math.order(a.len - i, b.len - j);
}

/// Number in a cell, or null for other text. "nan" is text, because NaN has no place in an order.
fn cellNumber(text: []const u8) ?f64 {
    const value = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isNan(value)) null else value;
}

fn cellText(tree: *const ui_core.UiTree, maybe_id: ?ui_core.UiNodeId) []const u8 {
    const id = maybe_id orelse return "";
    const idx = tree.resolveId(id) orelse return "";
    return tree.nodes.items[idx].text;
}
