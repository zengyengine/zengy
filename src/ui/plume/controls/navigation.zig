//! Navigation & Productivity Controls: Menubar, Breadcrumb & CommandPalette (`official.ui.plume`).

const std = @import("std");
const window = @import("window");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const sync = @import("../sync.zig");
const rounded = @import("../rounded_corners.zig");
const overlays = @import("overlays.zig");
const inputs = @import("inputs.zig");
const button = @import("button.zig");

/// Creates a top-level `Menubar` container (`row` with tight spacing).
pub fn menubar(
    tree: *ui_core.UiTree,
    th: *const theme.UiTheme,
    parent: ?usize,
    level: theme.SurfaceLevel,
) !usize {
    return skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .padding_edges = ui_core.Edges.xy(6, 2),
            .gap = 4,
            .align_items = .center,
            .bg_color = th.color(.pane_header_bg, level),
            .bg_ref = theme.ref(.pane_header_bg, level),
            .border_color = th.color(.group_border, level),
            .border_ref = theme.ref(.group_border, level),
            .border_widths = .{ 0, 0, 1, 0 },
        },
    }, .{ .part = .menubar, .min_height = .{ .metric = .header_height } });
}

/// Appends a hover-switchable `Menubar` menu trigger (`File`, `Edit`, `View`, `Help`) sharing `menubar_group`.
pub fn menubarMenu(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    bar_idx: usize,
    label: []const u8,
    menubar_group: u32,
    level: theme.SurfaceLevel,
) !overlays.MenuHandles {
    const mh = try overlays.menu(tree, mgr, th, bar_idx, label, level);
    if (mgr.findByNode(mh.trigger.node)) |tb| {
        if (tb.behavior == .menu_trigger) tb.behavior.menu_trigger.menubar_group = menubar_group;
    }
    return mh;
}

/// Handles for a clickable `Breadcrumb` trail (`Assets > Characters > Hero.gltf`).
pub const BreadcrumbHandles = struct {
    root: usize,
    items: [16]?ui_core.UiNodeId = @splat(null),
    count: usize = 0,
};

/// Creates a clickable `Breadcrumb` path trail (up to 12 segments).
pub fn breadcrumb(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    segments: []const []const u8,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !BreadcrumbHandles {
    if (segments.len > 16) return error.TooManyItems;
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .padding = 0,
            .gap = 4,
            .align_items = .center,
            .min_height = 20,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{ .part = .breadcrumb });
    var handles = BreadcrumbHandles{ .root = root };
    const n = segments.len;
    handles.count = n;
    for (0..n) |i| {
        if (i > 0) {
            _ = try skin.create(tree, th, root, .{
                .id = "",
                .kind = .custom,
                .pickable = false,
                .style = .{ .icon_ref = theme.ref(.text_dim, level), .width = 10, .height = 10, .min_height = 10, .padding = 0, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
                .paint_extra = .{ .icon = .{ .kind = .chevron_right, .size = 9, .color = th.color(.text_dim, level) } },
            }, .{ .part = .icon });
        }
        const is_last = (i + 1 == n);
        const btn = try skin.create(tree, th, root, .{
            .id = "",
            .kind = .button,
            .text = segments[i],
            .focusable = true,
            .cursor = .pointer,
            .style = .{
                .min_height = 18,
                .padding_edges = ui_core.Edges.xy(4, 2),
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .text_color = th.color(if (is_last) .text_main else .text_dim, level),
                .text_ref = theme.ref(if (is_last) .text_main else .text_dim, level),
            },
        }, .{ .part = .breadcrumb_item, .font = .font_small });
        const bid = tree.idOf(btn).?;
        handles.items[i] = bid;
        _ = try mgr.attach(bid, tag, .{ .button = .{} });
        try sync.bind(mgr, th, tree, bid, .{ .surface = .{ .level = level, .bg_hover = .item_hover } });
    }
    return handles;
}

/// Entry definition for `CommandPalette`.
pub const CommandEntry = struct {
    label: []const u8,
    shortcut: []const u8 = "",
    tag: []const u8 = "",
};

/// Handles for a `Ctrl+K` `CommandPalette` modal with fuzzy search and right-aligned shortcuts.
pub const CommandPaletteHandles = struct {
    backdrop: ui_core.UiNodeId,
    search_input: ui_core.UiNodeId,
    row_nodes: [64]?ui_core.UiNodeId = @splat(null),
    btn_nodes: [64]?ui_core.UiNodeId = @splat(null),
    count: usize = 0,
    dismiss_on_outside: bool = true,
    open: bool = false,
    /// Position of the keyboard highlight among the visible commands.
    highlighted: usize = 0,
    was_open: bool = false,
};

/// Creates a centered `CommandPalette` modal (`Ctrl+K` to toggle, real-time fuzzy filter, `Esc` to close).
pub fn commandPalette(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    entries: []const CommandEntry,
    visible: bool,
) !CommandPaletteHandles {
    if (entries.len > 64) return error.TooManyItems;
    const backdrop_idx = try skin.create(tree, th, null, .{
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
            .padding_edges = .{ .top = 60, .bottom = 0, .left = 0, .right = 0 },
            .align_items = .center,
            .justify_content = .start,
            .bg_color = th.color(.scrim, .floating),
            .bg_ref = theme.ref(.scrim, .floating),
        },
    }, .{ .part = .dialog_scrim });
    const panel_idx = try skin.create(tree, th, backdrop_idx, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .width = 380,
            .padding = 8,
            .gap = 6,
            .bg_color = th.color(.menu_bg, .floating),
            .bg_ref = theme.ref(.menu_bg, .floating),
            .border_color = th.color(.menu_border, .floating),
            .border_ref = theme.ref(.menu_border, .floating),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .palette_panel, .radius = .{ .metric = .corner_radius } });
    const search_id = try inputs.textInput(tree, mgr, th, panel_idx, .{
        .text = "",
        .tag = "cmd_search",
        .level = .floating,
    });
    const list_idx = try skin.create(tree, th, panel_idx, .{
        .id = "",
        .kind = .panel,
        .scrollable = true,
        .style = .{
            .direction = .column,
            .height = 200,
            .padding = 0,
            .gap = 2,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});

    var handles = CommandPaletteHandles{
        .backdrop = tree.idOf(backdrop_idx).?,
        .search_input = search_id,
        .open = visible,
    };
    const n = entries.len;
    handles.count = n;
    for (0..n) |i| {
        const e = entries[i];
        const row_idx = try skin.create(tree, th, list_idx, .{
            .id = "",
            .kind = .panel,
            .style = .{
                .direction = .row,
                .align_items = .center,
                .justify_content = .space_between,
                .padding_edges = ui_core.Edges.xy(8, 3),
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            },
        }, .{ .part = .palette_row, .min_height = .{ .metric = .row_height } });
        const btn_meta = try button.button(tree, mgr, th, row_idx, .{
            .label = e.label,
            .variant = .plain,
            .tag = e.tag,
            .level = .floating,
        });
        if (tree.resolveId(btn_meta.node)) |bi| {
            tree.nodes.items[bi].style.width_spec = .{ .grow = 1.0 };
            tree.nodes.items[bi].style.text_align = .left;
            skin.rebase(tree, bi);
        }
        if (e.shortcut.len > 0) {
            _ = try skin.create(tree, th, row_idx, .{
                .id = "",
                .kind = .label,
                .pickable = false,
                .text = e.shortcut,
                .style = .{
                    .padding = 0,
                    .min_height = 14,
                    .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                    .text_color = th.color(.text_dim, .floating),
                    .text_ref = theme.ref(.text_dim, .floating),
                },
            }, .{ .part = .palette_text, .font = .font_small });
        }
        handles.row_nodes[i] = tree.idOf(row_idx).?;
        handles.btn_nodes[i] = btn_meta.node;
    }
    return handles;
}

/// Handles `Ctrl+K` toggle, `Esc` dismiss, and real-time fuzzy filtering on `CommandPalette`.
pub fn syncCommandPalette(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    input: *const window.InputService,
    th: *const theme.UiTheme,
    cp: *CommandPaletteHandles,
) void {
    if (input.modifiers.isShortcut() and input.wasKeyPressed(window.KeyCode.a + 10)) { // 'K' = 4 + 10 = 14
        cp.open = !cp.open;
    }
    if (cp.open and !cp.was_open) {
        cp.highlighted = 0;
        if (tree.resolveId(cp.search_input)) |si| {
            tree.setNodeText(si, "") catch {};
            tree.setFocus(si, false);
        }
    }
    if (cp.open and input.wasKeyPressed(window.KeyCode.escape)) cp.open = false;
    if (cp.open and cp.dismiss_on_outside and input.wasMouseClicked(.left)) {
        if (tree.hitTest(input.mouse_x, input.mouse_y)) |hit_idx| {
            if (tree.resolveId(cp.backdrop)) |bi| {
                if (hit_idx == bi) cp.open = false;
            }
        }
    }

    if (cp.open) {
        const query = if (tree.resolveId(cp.search_input)) |si| tree.nodes.items[si].text else "";
        var matches: [64]usize = undefined;
        var match_count: usize = 0;
        for (0..cp.count) |i| {
            const bid = cp.btn_nodes[i] orelse continue;
            const bi = tree.resolveId(bid) orelse continue;
            if (!fuzzyMatch(tree.nodes.items[bi].text, query)) continue;
            matches[match_count] = i;
            match_count += 1;
        }
        if (match_count > 0) {
            if (input.wasKeyPressedOrRepeated(window.KeyCode.down)) cp.highlighted = (cp.highlighted + 1) % match_count;
            if (input.wasKeyPressedOrRepeated(window.KeyCode.up)) cp.highlighted = (cp.highlighted + match_count - 1) % match_count;
            cp.highlighted = @min(cp.highlighted, match_count - 1);
        }
        const active: ?usize = if (match_count > 0) matches[cp.highlighted] else null;
        // `Enter` in the search field runs the highlighted command, reported like a click.
        const searching = tree.focused_node != null and tree.focused_node == tree.resolveId(cp.search_input);
        if (searching and input.wasKeyPressed(window.KeyCode.enter)) {
            if (active) |i| {
                const bid = cp.btn_nodes[i].?;
                const tag = if (mgr.findByNode(bid)) |b| b.tag else "";
                mgr.event_queue.push(.{ .node = bid, .tag = tag, .payload = .{ .activate = {} } }) catch {};
            }
        }
        for (0..cp.count) |i| {
            if (cp.row_nodes[i]) |rid| {
                if (tree.resolveId(rid)) |ri| {
                    const label = if (cp.btn_nodes[i]) |bid|
                        (if (tree.resolveId(bid)) |bi| tree.nodes.items[bi].text else "")
                    else
                        "";
                    const vis = fuzzyMatch(label, query);
                    tree.setVisibility(ri, vis);
                    if (cp.btn_nodes[i]) |bid| {
                        if (tree.resolveId(bid)) |bi| {
                            var s: skin.States = .of(&tree.nodes.items[bi]);
                            s.hovered = s.hovered or active == i;
                            skin.open(tree, ri);
                            skin.paint(tree, ri, th, .bg, if (s.hovered) .item_hover else null, .floating);
                            skin.close(tree, ri, s);
                        }
                    }
                }
            }
        }
        for (mgr.eventsSlice()) |ev| {
            if (ev.payload != .activate) continue;
            for (0..cp.count) |i| {
                if (cp.btn_nodes[i]) |bid| {
                    if (std.meta.eql(ev.node, bid)) cp.open = false;
                }
            }
        }
    }

    if (tree.resolveId(cp.backdrop)) |bi| tree.setVisibility(bi, cp.open);
    cp.was_open = cp.open;
}

fn fuzzyMatch(haystack: []const u8, query: []const u8) bool {
    if (query.len == 0) return true;
    var qi: usize = 0;
    for (haystack) |hc| {
        if (std.ascii.toLower(hc) == std.ascii.toLower(query[qi])) {
            qi += 1;
            if (qi == query.len) return true;
        }
    }
    return false;
}
