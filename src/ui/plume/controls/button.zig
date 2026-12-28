//! Button & Segmented Button Controls (`official.ui.plume`).

const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const style = @import("../style.zig");
const tokens = @import("../tokens.zig");
const sync = @import("../sync.zig");
const rounded = @import("../rounded_corners.zig");

/// Visual variants for `PlumeButton`.
pub const ButtonVariant = enum {
    normal,
    primary,
    plain,
    tool,
    /// Confirms something that destroys data.
    danger,

    /// Returns `.primary` when `is_selected` is true, otherwise `.normal`.
    pub fn selected(is_selected: bool) ButtonVariant {
        return if (is_selected) .primary else .normal;
    }

    /// Style sheet part of the variant.
    pub fn part(self: ButtonVariant) style.Part {
        return switch (self) {
            .normal => .button,
            .primary => .button_primary,
            .plain => .button_plain,
            .tool => .button_tool,
            .danger => .button_danger,
        };
    }
};

/// Configuration properties for `button`.
pub const ButtonProps = struct {
    label: []const u8 = "",
    icon: ?graphics.IconKind = null,
    /// Icon from a file, shown instead of `icon`. See `svg.Icon.shape`.
    shape: ?ui_core.IconShape = null,
    variant: ButtonVariant = .normal,
    corners: rounded.RoundedCorners = .all,
    disabled: bool = false,
    activate_on_press: bool = false,
    width_spec: ?ui_core.SizeSpec = null,
    tag: []const u8 = "",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this button only.
    style: ?*const style.PartStyle = null,
    /// `null` sits one level above the surrounding container surface.
    level: ?theme.SurfaceLevel = null,
};

/// Metadata stored per button for dynamic theme synchronization.
pub const ButtonStyleMeta = struct {
    node: ui_core.UiNodeId,
    variant: ButtonVariant,
    level: theme.SurfaceLevel,
};

/// Creates a styled button node and attaches `ButtonBehavior`.
pub fn button(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: ButtonProps,
) !ButtonStyleMeta {
    const level = props.level orelse theme.inheritedLevel(tree, parent);
    const colors = buttonTokens(props.variant, .{ .disabled = props.disabled });
    const bg_tok = colors.bg;
    const txt_tok = colors.text;

    const has_icon = props.icon != null or props.shape != null;
    const extra: ui_core.PaintExtra = if (has_icon) .{
        .icon = .{
            .kind = props.icon orelse .file,
            .shape = props.shape,
            .size = 14.0,
            .color = th.color(txt_tok, level),
        },
    } else .none;

    const idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .button,
        .text = props.label,
        .focusable = true,
        .disabled = props.disabled,
        .cursor = if (props.disabled) .default else .pointer,
        .paint_extra = extra,
        .style = .{
            .icon_ref = theme.ref(txt_tok, level),
            .border_color = th.color(.button_border, level),
            .border_ref = theme.ref(.button_border, level),
            .direction = .row,
            .width_spec = props.width_spec,
            .min_width = if (has_icon and props.label.len == 0) 24.0 else 0.0,
            .padding_edges = if (has_icon and props.label.len == 0)
                ui_core.Edges.all(4)
            else if (props.width_spec != null)
                ui_core.Edges.xy(4, 4)
            else
                ui_core.Edges.xy(10, 4),
            .align_items = .center,
            .justify_content = .center,
            .text_align = .center,
            .bg_color = th.color(bg_tok, level),
            .bg_ref = theme.ref(bg_tok, level),
            .text_color = th.color(txt_tok, level),
            .text_ref = theme.ref(txt_tok, level),
        },
    }, .{ .part = props.variant.part(), .radius = .{ .metric = .corner_radius }, .corners = props.corners, .min_height = .{ .metric = .row_height }, .font = .font_medium });
    const nid = tree.idOf(idx).?;
    _ = try mgr.attach(nid, props.tag, .{
        .button = .{ .activate_on_press = props.activate_on_press },
    });
    const meta: ButtonStyleMeta = .{
        .node = nid,
        .variant = props.variant,
        .level = level,
    };
    try skin.dress(tree, idx, props.class, &.{.{ idx, props.style }});
    try sync.bind(mgr, th, tree, nid, .{ .button = meta });
    return meta;
}

const ButtonTokens = struct { bg: tokens.ThemeToken, text: tokens.ThemeToken };

fn buttonTokens(variant: ButtonVariant, s: skin.States) ButtonTokens {
    return .{
        .bg = switch (variant) {
            .normal, .tool => if (s.disabled) .button_bg_disabled else if (s.pressed) .button_bg_pressed else if (s.hovered) .button_bg_hover else .button_bg,
            .primary => if (s.disabled) .button_primary_bg_disabled else if (s.pressed) .button_primary_bg_pressed else if (s.hovered) .button_primary_bg_hover else .button_primary_bg,
            .danger => if (s.disabled) .button_primary_bg_disabled else if (s.pressed) .button_danger_bg_pressed else if (s.hovered) .button_danger_bg_hover else .button_danger_bg,
            .plain => if (s.disabled) .button_plain_bg else if (s.pressed) .button_plain_bg_pressed else if (s.hovered) .button_plain_bg_hover else .button_plain_bg,
        },
        .text = switch (variant) {
            .normal, .tool, .plain => if (s.disabled) .button_text_disabled else .button_text,
            .primary => if (s.disabled) .button_primary_text_disabled else .button_primary_text,
            .danger => if (s.disabled) .button_primary_text_disabled else .button_danger_text,
        },
    };
}

/// Synchronizes button colors with hover/pressed/disabled state.
pub fn syncButtonStyle(
    tree: *ui_core.UiTree,
    th: *const theme.UiTheme,
    meta: ButtonStyleMeta,
) void {
    const idx = tree.resolveId(meta.node) orelse return;
    const states: skin.States = .of(&tree.nodes.items[idx]);
    // The node remembers the variant so that later frames agree with this call.
    tree.nodes.items[idx].variant = @as(u8, @intCast(@backingInt(meta.variant))) + 1;
    skin.setPart(tree, idx, meta.variant.part());
    paintButton(tree, th, idx, buttonTokens(meta.variant, states), states, meta.level, 10 + @as(u64, @backingInt(meta.variant)));
}

/// Synchronizes the colours of a tab with its selection and pointer state.
pub fn syncTabStyle(tree: *ui_core.UiTree, th: *const theme.UiTheme, meta: ButtonStyleMeta) void {
    const idx = tree.resolveId(meta.node) orelse return;
    const s: skin.States = .of(&tree.nodes.items[idx]);
    skin.setPart(tree, idx, .tab);
    const colors: ButtonTokens = if (s.checked) .{
        .bg = if (s.pressed) .tab_active_bg_pressed else if (s.hovered) .tab_active_bg_hover else .tab_active_bg,
        .text = .tab_active_text,
    } else .{
        .bg = if (s.pressed) .tab_bg_pressed else if (s.hovered) .tab_bg_hover else .tab_bg,
        .text = if (s.disabled) .tab_text_disabled else .tab_text,
    };
    paintButton(tree, th, idx, colors, s, meta.level, 9);
}

fn paintButton(tree: *ui_core.UiTree, th: *const theme.UiTheme, idx: usize, colors: ButtonTokens, states: skin.States, level: theme.SurfaceLevel, key: u64) void {
    if (skin.steady(tree, idx, states, key)) return;
    skin.open(tree, idx);
    skin.paint(tree, idx, th, .bg, colors.bg, level);
    skin.paint(tree, idx, th, .text, colors.text, level);
    if (tree.nodes.items[idx].paint_extra == .icon) skin.paint(tree, idx, th, .icon, colors.text, level);
    if (states.disabled or states.checked) skin.emphasize(tree, idx, &.{ .bg, .text });
    skin.close(tree, idx, states);
    skin.settle(tree, idx, key);
}
