//! Checkbox, Radio, ToggleSwitch & DisclosureToggle Controls (`official.ui.plume`).

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const style = @import("../style.zig");
const sync = @import("../sync.zig");

/// Handles for synchronizing a Checkbox or Radio visual state.
pub const ToggleVisualMeta = struct {
    root: ui_core.UiNodeId,
    box: ui_core.UiNodeId,
    mark: ui_core.UiNodeId,
    level: theme.SurfaceLevel,
    kind: enum { checkbox, radio, toggle_switch, disclosure },
};

/// Looks of the parts of a `checkbox` or `radio`.
pub const ToggleStyle = struct {
    row: ?*const style.PartStyle = null,
    box: ?*const style.PartStyle = null,
    mark: ?*const style.PartStyle = null,
    label: ?*const style.PartStyle = null,
};

/// Configuration properties for `checkbox`.
pub const CheckboxProps = struct {
    label: []const u8 = "",
    checked: bool = false,
    fast_click: bool = false,
    disabled: bool = false,
    auto_update: bool = true,
    tag: []const u8 = "",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this widget only.
    style: ToggleStyle = .{},
    /// `null` sits one level above the surrounding container surface.
    level: ?theme.SurfaceLevel = null,
};

/// Creates a styled checkbox with optional caption label.
pub fn checkbox(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: CheckboxProps,
) !ToggleVisualMeta {
    const level = props.level orelse theme.inheritedLevel(tree, parent);
    const root_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .focusable = true,
        .disabled = props.disabled,
        .cursor = if (props.disabled) .default else .pointer,
        .style = .{
            .direction = .row,
            .padding = 0,
            .gap = 6,
            .align_items = .center,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{ .part = .checkbox, .min_height = .{ .metric = .row_height } });
    tree.nodes.items[root_idx].checked = props.checked;

    const size: skin.Size = .{ .metric = .checkbox_size };
    const box_idx = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .padding = 0,
            .align_items = .center,
            .justify_content = .center,
            .border_widths = .{ 1, 1, 1, 1 },
            .bg_color = th.color(if (props.checked) .checkbox_bg_checked else .checkbox_bg, level),
            .bg_ref = theme.ref(if (props.checked) .checkbox_bg_checked else .checkbox_bg, level),
            .border_color = th.color(.checkbox_border, level),
            .border_ref = theme.ref(.checkbox_border, level),
        },
    }, .{ .part = .checkbox_box, .width = size, .height = size, .min_height = size, .radius = .{ .metric = .corner_radius } });

    const mark_size: skin.Size = .{ .metric = .checkbox_size, .add = -6 };
    const mark_idx = try skin.create(tree, th, box_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .icon_ref = theme.ref(.checkbox_mark, level),
            .position = .absolute,
            .left = 3,
            .top = 3,
            .padding = 0,
            .visible = props.checked,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = .{
            .icon = .{
                .kind = .check,
                .size = 12,
                .color = th.color(.checkbox_mark, level),
            },
        },
    }, .{ .part = .checkbox_mark, .width = mark_size, .height = mark_size, .min_height = mark_size, .icon_size = mark_size });

    var label_idx = root_idx;
    if (props.label.len > 0) {
        label_idx = try skin.create(tree, th, root_idx, .{
            .id = "",
            .kind = .label,
            .pickable = false,
            .text = props.label,
            .style = .{
                .padding = 0,
                .min_height = 16,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .text_color = th.color(if (props.disabled) .checkbox_text_disabled else .checkbox_text, level),
                .text_ref = theme.ref(if (props.disabled) .checkbox_text_disabled else .checkbox_text, level),
            },
        }, .{ .part = .checkbox_label, .font = .font_medium });
    }

    const root_id = tree.idOf(root_idx).?;
    _ = try mgr.attach(root_id, props.tag, .{
        .checkbox = .{
            .checked = props.checked,
            .fast_click = props.fast_click,
            .auto_update = props.auto_update,
        },
    });

    const meta: ToggleVisualMeta = .{
        .root = root_id,
        .box = tree.idOf(box_idx).?,
        .mark = tree.idOf(mark_idx).?,
        .level = level,
        .kind = .checkbox,
    };
    try skin.dress(tree, root_idx, props.class, &.{
        .{ root_idx, props.style.row },
        .{ box_idx, props.style.box },
        .{ mark_idx, props.style.mark },
        .{ label_idx, if (props.label.len > 0) props.style.label else null },
    });
    try sync.bind(mgr, th, tree, meta.root, .{ .toggle = meta });
    return meta;
}

/// Configuration properties for `radio`.
pub const RadioProps = struct {
    label: []const u8 = "",
    group_id: u32 = 1,
    checked: bool = false,
    fast_click: bool = false,
    disabled: bool = false,
    auto_update: bool = true,
    tag: []const u8 = "",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this widget only.
    style: ToggleStyle = .{},
    /// `null` sits one level above the surrounding container surface.
    level: ?theme.SurfaceLevel = null,
};

/// Creates a styled radio button belonging to `group_id`.
pub fn radio(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: RadioProps,
) !ToggleVisualMeta {
    const level = props.level orelse theme.inheritedLevel(tree, parent);
    const root_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .focusable = true,
        .disabled = props.disabled,
        .cursor = if (props.disabled) .default else .pointer,
        .style = .{
            .direction = .row,
            .padding = 0,
            .gap = 6,
            .align_items = .center,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{ .part = .radio, .min_height = .{ .metric = .row_height } });
    tree.nodes.items[root_idx].checked = props.checked;

    const size: skin.Size = .{ .metric = .radio_size };
    const box_idx = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .padding = 4,
            .border_widths = .{ 2, 2, 2, 2 },
            .bg_color = th.color(.radio_bg, level),
            .bg_ref = theme.ref(.radio_bg, level),
            .border_color = th.color(if (props.checked) .radio_mark else .radio_border, level),
            .border_ref = theme.ref(if (props.checked) .radio_mark else .radio_border, level),
        },
    }, .{ .part = .radio_box, .width = size, .height = size, .min_height = size, .radius = .{ .metric = .radio_size, .scale = 0.5 } });

    const mark_size: skin.Size = .{ .metric = .radio_size, .add = -8 };
    const mark_idx = try skin.create(tree, th, box_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .padding = 0,
            .visible = props.checked,
            .bg_color = th.color(.radio_mark, level),
            .bg_ref = theme.ref(.radio_mark, level),
        },
    }, .{ .part = .radio_mark, .width = mark_size, .height = mark_size, .min_height = mark_size, .radius = .{ .metric = .radio_size, .scale = 0.5, .add = -4 } });

    var label_idx = root_idx;
    if (props.label.len > 0) {
        label_idx = try skin.create(tree, th, root_idx, .{
            .id = "",
            .kind = .label,
            .pickable = false,
            .text = props.label,
            .style = .{
                .padding = 0,
                .min_height = 16,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .text_color = th.color(if (props.disabled) .checkbox_text_disabled else .checkbox_text, level),
                .text_ref = theme.ref(if (props.disabled) .checkbox_text_disabled else .checkbox_text, level),
            },
        }, .{ .part = .radio_label, .font = .font_medium });
    }

    const root_id = tree.idOf(root_idx).?;
    _ = try mgr.attach(root_id, props.tag, .{
        .radio = .{
            .group_id = props.group_id,
            .checked = props.checked,
            .fast_click = props.fast_click,
            .auto_update = props.auto_update,
        },
    });

    const meta: ToggleVisualMeta = .{
        .root = root_id,
        .box = tree.idOf(box_idx).?,
        .mark = tree.idOf(mark_idx).?,
        .level = level,
        .kind = .radio,
    };
    try skin.dress(tree, root_idx, props.class, &.{
        .{ root_idx, props.style.row },
        .{ box_idx, props.style.box },
        .{ mark_idx, props.style.mark },
        .{ label_idx, if (props.label.len > 0) props.style.label else null },
    });
    try sync.bind(mgr, th, tree, meta.root, .{ .toggle = meta });
    return meta;
}

/// Looks of the parts of a `toggleSwitch`.
pub const SwitchStyle = struct {
    track: ?*const style.PartStyle = null,
    knob: ?*const style.PartStyle = null,
};

/// Configuration properties for `toggleSwitch`.
pub const ToggleSwitchProps = struct {
    checked: bool = false,
    fast_click: bool = true,
    disabled: bool = false,
    auto_update: bool = true,
    tag: []const u8 = "",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this widget only.
    style: SwitchStyle = .{},
    /// `null` sits one level above the surrounding container surface.
    level: ?theme.SurfaceLevel = null,
};

/// Creates a pill-shaped sliding toggle switch (32x18px).
pub fn toggleSwitch(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: ToggleSwitchProps,
) !ToggleVisualMeta {
    const level = props.level orelse theme.inheritedLevel(tree, parent);
    const w = th.metrics.toggle_width;
    const root_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .custom,
        .focusable = true,
        .disabled = props.disabled,
        .cursor = if (props.disabled) .default else .pointer,
        .style = .{
            .padding = 0,
            .border_widths = .{ 1, 1, 1, 1 },
            .bg_color = th.color(if (props.checked) .switch_bg_checked else .switch_bg, level),
            .bg_ref = theme.ref(if (props.checked) .switch_bg_checked else .switch_bg, level),
            .border_color = th.color(.switch_border, level),
            .border_ref = theme.ref(.switch_border, level),
        },
    }, .{ .part = .switch_track, .width = .{ .metric = .toggle_width }, .height = .{ .metric = .toggle_height }, .min_height = .{ .metric = .toggle_height }, .radius = .{ .metric = .corner_radius } });
    tree.nodes.items[root_idx].checked = props.checked;

    const slide_idx = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .position = .absolute,
            .left = if (props.checked) w * 0.5 else 2.0,
            .top = 2.0,
            .padding = 0,
            .bg_color = th.color(.switch_slide, level),
            .bg_ref = theme.ref(.switch_slide, level),
        },
    }, .{ .part = .switch_knob, .width = .{ .metric = .toggle_width, .scale = 0.5, .add = -2 }, .height = .{ .metric = .toggle_height, .add = -4 }, .min_height = .{ .metric = .toggle_height, .add = -4 }, .radius = .{ .metric = .corner_radius } });

    tree.nodes.items[root_idx].role = .switch_control;
    const root_id = tree.idOf(root_idx).?;
    _ = try mgr.attach(root_id, props.tag, .{
        .checkbox = .{
            .checked = props.checked,
            .fast_click = props.fast_click,
            .auto_update = props.auto_update,
        },
    });

    const meta: ToggleVisualMeta = .{
        .root = root_id,
        .box = root_id,
        .mark = tree.idOf(slide_idx).?,
        .level = level,
        .kind = .toggle_switch,
    };
    try skin.dress(tree, root_idx, props.class, &.{ .{ root_idx, props.style.track }, .{ slide_idx, props.style.knob } });
    try sync.bind(mgr, th, tree, meta.root, .{ .toggle = meta });
    return meta;
}

/// Synchronizes visual appearance of checkbox/radio/switch with `checked` and `disabled` state.
pub fn syncToggleStyle(
    tree: *ui_core.UiTree,
    th: *const theme.UiTheme,
    meta: ToggleVisualMeta,
) void {
    const r_idx = tree.resolveId(meta.root) orelse return;
    const b_idx = tree.resolveId(meta.box) orelse return;
    const m_idx = tree.resolveId(meta.mark) orelse return;
    var s: skin.States = .of(&tree.nodes.items[r_idx]);
    if (meta.kind == .disclosure) s.checked = tree.nodes.items[r_idx].expanded;
    const hot = s.hovered and !s.disabled;
    const level = meta.level;

    if (b_idx != r_idx) {
        if (!skin.steady(tree, r_idx, s, 6)) {
            skin.open(tree, r_idx);
            skin.close(tree, r_idx, s);
            skin.settle(tree, r_idx, 6);
        }
    }
    // The mark is placed from the measured size of the box.
    const track = tree.nodes.items[b_idx].layout;
    const key = std.hash.int((@as(u64, @as(u32, @bitCast(track.width))) << 32) | @as(u32, @bitCast(track.height)));
    if (!skin.steady(tree, b_idx, s, key) or !skin.steady(tree, m_idx, s, key)) {
        skin.open(tree, b_idx);
        skin.open(tree, m_idx);
        switch (meta.kind) {
            .checkbox => {
                tree.setVisibility(m_idx, s.checked);
                skin.paint(tree, b_idx, th, .bg, if (s.disabled)
                    .checkbox_bg_disabled
                else if (s.checked)
                    (if (hot) .checkbox_bg_checked_hover else .checkbox_bg_checked)
                else if (hot) .checkbox_bg_hover else .checkbox_bg, level);
                skin.paint(tree, b_idx, th, .border, if (hot) .checkbox_border_hover else .checkbox_border, level);
                tree.nodes.items[b_idx].style.border_widths = @splat(if (hot) 2 else 1);
                fitInside(tree, b_idx, m_idx, 6);
            },
            .radio => {
                tree.setVisibility(m_idx, s.checked);
                skin.paint(tree, b_idx, th, .border, if (s.checked)
                    (if (hot) .radio_mark_hover else .radio_mark)
                else if (hot) .radio_border_hover else .radio_border, level);
                tree.nodes.items[b_idx].style.border_widths = @splat(if (hot) 2 else 1);
            },
            .toggle_switch => {
                skin.paint(tree, b_idx, th, .bg, if (s.disabled)
                    .switch_bg_disabled
                else if (s.checked)
                    (if (hot) .switch_bg_checked_hover else .switch_bg_checked)
                else if (hot) .switch_bg_hover else .switch_bg, level);
                skin.paint(tree, b_idx, th, .border, if (hot) .switch_border_hover else .switch_border, level);
                tree.nodes.items[b_idx].style.border_widths = @splat(if (hot) 2 else 1);
                skin.paint(tree, m_idx, th, .bg, if (s.disabled) .switch_slide_disabled else .switch_slide, level);
                const metrics = if (skin.of(tree, b_idx)) |own| &own.th.metrics else &th.metrics;
                const w = if (track.width > 0) track.width else metrics.toggle_width;
                const h = if (track.height > 0) track.height else metrics.toggle_height;
                const knob = &tree.nodes.items[m_idx].style;
                knob.width = @max(0, w * 0.5 - 2);
                knob.height = @max(0, h - 4);
                knob.min_height = @max(0, h - 4);
                const left = if (s.checked) w * 0.5 else 2;
                if (knob.left != left) {
                    knob.left = left;
                    tree.markLayoutDirty();
                }
            },
            .disclosure => {
                const node = &tree.nodes.items[m_idx];
                const kind: graphics.IconKind = if (s.checked) .chevron_down else .chevron_right;
                if (node.paint_extra == .icon and node.paint_extra.icon.kind != kind) {
                    node.paint_extra.icon.kind = kind;
                    tree.markPaintDirty();
                }
            },
        }
        if (meta.kind != .disclosure and (s.checked or s.disabled)) skin.emphasize(tree, b_idx, &.{ .bg, .border });
        if (s.disabled) skin.emphasize(tree, m_idx, &.{.bg});
        skin.close(tree, b_idx, s);
        skin.close(tree, m_idx, s);
        skin.settle(tree, b_idx, key);
        skin.settle(tree, m_idx, key);
    }

    for (0..tree.nodes.items[r_idx].children.items.len) |i| {
        const child = tree.nodes.items[r_idx].children.items[i];
        if (tree.nodes.items[child].kind != .label) continue;
        if (skin.steady(tree, child, s, 6)) continue;
        skin.open(tree, child);
        if (meta.kind != .disclosure) {
            skin.paint(tree, child, th, .text, if (s.disabled) .checkbox_text_disabled else .checkbox_text, level);
            if (s.disabled) skin.emphasize(tree, child, &.{.text});
        }
        skin.close(tree, child, s);
        skin.settle(tree, child, 6);
    }
}

/// Keeps a square mark `margin` smaller than the box around it, once the box has a size.
fn fitInside(tree: *ui_core.UiTree, box: usize, mark: usize, margin: f32) void {
    const size = @min(tree.nodes.items[box].layout.width, tree.nodes.items[box].layout.height) - margin;
    if (size <= 0) return;
    const node = &tree.nodes.items[mark];
    node.style.width = size;
    node.style.height = size;
    node.style.min_height = size;
    if (node.paint_extra == .icon) node.paint_extra.icon.size = size;
}

/// Looks of the parts of an `accordion`.
pub const AccordionStyle = struct {
    frame: ?*const style.PartStyle = null,
    header: ?*const style.PartStyle = null,
    icon: ?*const style.PartStyle = null,
    title: ?*const style.PartStyle = null,
    body: ?*const style.PartStyle = null,
};

/// Configuration properties for `disclosureToggle` and `accordion`.
pub const AccordionProps = struct {
    title: []const u8 = "",
    expanded: bool = true,
    tag: []const u8 = "",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this widget only.
    style: AccordionStyle = .{},
    /// `null` sits one level above the surrounding container surface.
    level: ?theme.SurfaceLevel = null,
};

/// Handles for a collapsible `accordion` section.
pub const AccordionHandles = struct {
    meta: ToggleVisualMeta,
    body: usize,
};

/// Creates a disclosure toggle button (`>` / `v`) linked to `target_body`.
pub fn disclosureToggle(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    label_text: []const u8,
    expanded: bool,
    target_body: ?ui_core.UiNodeId,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !ToggleVisualMeta {
    const root_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .focusable = true,
        .cursor = .pointer,
        .style = .{
            .direction = .row,
            .padding_edges = ui_core.Edges.xy(6, 4),
            .gap = 6,
            .align_items = .center,
            .bg_color = th.color(.subpane_header_bg, level),
            .bg_ref = theme.ref(.subpane_header_bg, level),
        },
    }, .{ .part = .disclosure, .min_height = .{ .metric = .row_height }, .radius = .{ .metric = .corner_radius } });
    tree.nodes.items[root_idx].expanded = expanded;

    const icon_idx = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .custom,
        .style = .{
            .icon_ref = theme.ref(.text_main, level),
            .width = 14,
            .height = 14,
            .min_height = 14,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = .{
            .icon = .{
                .kind = if (expanded) .chevron_down else .chevron_right,
                .size = 12,
                .color = th.color(.text_main, level),
            },
        },
    }, .{ .part = .disclosure_icon });

    if (label_text.len > 0) {
        _ = try skin.create(tree, th, root_idx, .{
            .id = "",
            .kind = .label,
            .text = label_text,
            .style = .{
                .padding = 0,
                .min_height = 16,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .text_color = th.color(.text_main, level),
                .text_ref = theme.ref(.text_main, level),
            },
        }, .{ .part = .disclosure_label, .font = .font_medium });
    }

    const root_id = tree.idOf(root_idx).?;
    _ = try mgr.attach(root_id, tag, .{
        .disclosure = .{
            .expanded = expanded,
            .target_body = target_body,
        },
    });

    const meta: ToggleVisualMeta = .{
        .root = root_id,
        .box = root_id,
        .mark = tree.idOf(icon_idx).?,
        .level = level,
        .kind = .disclosure,
    };
    try sync.bind(mgr, th, tree, meta.root, .{ .toggle = meta });
    return meta;
}

/// Creates an expandable/collapsible `accordion` section (header + collapsible body).
pub fn accordion(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: AccordionProps,
) !AccordionHandles {
    const level = props.level orelse theme.inheritedLevel(tree, parent);
    const outer = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .padding = 0,
            .gap = 0,
            .border_color = th.color(.group_border, level),
            .border_ref = theme.ref(.group_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
            .bg_color = th.color(.group_bg, level),
            .bg_ref = theme.ref(.group_bg, level),
        },
    }, .{ .part = .accordion, .radius = .{ .metric = .corner_radius } });

    const body = try skin.create(tree, th, outer, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .padding = 6,
            .gap = 4,
            .visible = props.expanded,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{ .part = .accordion_body });

    // Insert disclosure header before body by creating it and swapping child order.
    const meta = try disclosureToggle(
        tree,
        mgr,
        th,
        outer,
        props.title,
        props.expanded,
        tree.idOf(body).?,
        props.tag,
        level,
    );
    const children = &tree.nodes.items[outer].children;
    if (children.items.len == 2) {
        const tmp = children.items[0];
        children.items[0] = children.items[1];
        children.items[1] = tmp;
    }

    const header = tree.resolveId(meta.root).?;
    const mark = tree.resolveId(meta.mark).?;
    const title = if (props.title.len > 0) tree.nodes.items[header].children.items[1] else header;
    try skin.dress(tree, outer, props.class, &.{
        .{ outer, props.style.frame },
        .{ header, props.style.header },
        .{ mark, props.style.icon },
        .{ title, if (props.title.len > 0) props.style.title else null },
        .{ body, props.style.body },
    });
    return .{ .meta = meta, .body = body };
}

/// Handles for a multi-select `ToggleGroup` segmented bar (up to 8 segments).
pub const ToggleGroupHandles = struct {
    root: usize,
    items: [16]?ui_core.UiNodeId = @splat(null),
    active: [16]bool = @splat(false),
    count: usize = 0,
    level: theme.SurfaceLevel = .higher,
};

/// Creates a multi-select segmented `ToggleGroup` (e.g. `[Mesh] [Light] [Collider]`).
pub fn toggleGroup(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    labels: []const []const u8,
    initial_active: []const bool,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !ToggleGroupHandles {
    if (labels.len > 16) return error.TooManyItems;
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .padding = 2,
            .gap = 2,
            .bg_color = th.color(.group_bg, level),
            .bg_ref = theme.ref(.group_bg, level),
            .border_color = th.color(.field_border, level),
            .border_ref = theme.ref(.field_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .toggle_group, .radius = .{ .metric = .corner_radius } });
    var handles = ToggleGroupHandles{ .root = root, .level = level };
    const n = labels.len;
    handles.count = n;
    for (0..n) |i| {
        const on = if (i < initial_active.len) initial_active[i] else false;
        handles.active[i] = on;
        const seg = try skin.create(tree, th, root, .{
            .id = "",
            .kind = .button,
            .text = labels[i],
            .focusable = true,
            .cursor = .pointer,
            .style = .{
                .padding_edges = ui_core.Edges.xy(8, 3),
                .text_align = .center,
                .bg_color = th.color(if (on) .button_primary_bg else .button_bg, level),
                .bg_ref = theme.ref(if (on) .button_primary_bg else .button_bg, level),
                .text_color = th.color(if (on) .button_primary_text else .button_text, level),
                .text_ref = theme.ref(if (on) .button_primary_text else .button_text, level),
                .border_color = th.color(if (on) .focus_ring else .field_border, level),
                .border_ref = theme.ref(if (on) .focus_ring else .field_border, level),
                .border_widths = .{ 1, 1, 1, 1 },
            },
        }, .{ .part = .toggle_item, .min_height = .{ .metric = .row_height, .add = -2 }, .font = .font_small, .radius = .{ .metric = .corner_radius } });
        tree.nodes.items[seg].selected = on;
        const sid = tree.idOf(seg).?;
        handles.items[i] = sid;
        _ = try mgr.attach(sid, tag, .{ .button = .{} });
    }
    return handles;
}

/// Processes clicks and updates segment colors on a `ToggleGroup`.
pub fn syncToggleGroup(
    tree: *ui_core.UiTree,
    mgr: *const ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    tg: *ToggleGroupHandles,
) void {
    for (mgr.eventsSlice()) |ev| {
        if (ev.payload != .activate) continue;
        for (0..tg.count) |i| {
            if (tg.items[i]) |sid| {
                if (std.meta.eql(ev.node, sid)) {
                    tg.active[i] = !tg.active[i];
                }
            }
        }
    }
    for (0..tg.count) |i| {
        const idx = tree.resolveId(tg.items[i] orelse continue) orelse continue;
        const on = tg.active[i];
        tree.nodes.items[idx].selected = on;
        const s: skin.States = .of(&tree.nodes.items[idx]);
        skin.open(tree, idx);
        skin.paint(tree, idx, th, .bg, if (on)
            (if (s.hovered) .button_primary_bg_hover else .button_primary_bg)
        else if (s.hovered) .button_bg_hover else .button_bg, tg.level);
        skin.paint(tree, idx, th, .text, if (on) .button_primary_text else .button_text, tg.level);
        skin.paint(tree, idx, th, .border, if (on) .focus_ring else if (s.hovered) .field_border_hover else .field_border, tg.level);
        if (on) skin.emphasize(tree, idx, &.{ .bg, .text, .border });
        skin.close(tree, idx, s);
    }
}
