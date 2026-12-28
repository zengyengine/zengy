//! TextInput, Slider, NumberInput & Vec3Input Controls (`official.ui.plume`).

const std = @import("std");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const style = @import("../style.zig");
const sync = @import("../sync.zig");
const tokens = @import("../tokens.zig");

/// Configuration properties for `textInput`.
pub const TextInputProps = struct {
    text: []const u8 = "",
    placeholder: []const u8 = "",
    max_len: usize = 256,
    disabled: bool = false,
    width_spec: ?ui_core.SizeSpec = null,
    tag: []const u8 = "",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this widget only.
    style: ?*const style.PartStyle = null,
    /// `null` sits one level above the surrounding container surface.
    level: ?theme.SurfaceLevel = null,
};

/// Creates a themed single-line text input box.
pub fn textInput(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: TextInputProps,
) !ui_core.UiNodeId {
    const level = props.level orelse theme.inheritedLevel(tree, parent);
    const idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .textbox,
        .text = props.text,
        .placeholder = props.placeholder,
        .focusable = true,
        .disabled = props.disabled,
        .cursor = .text,
        .style = .{
            .width_spec = props.width_spec,
            .padding_edges = ui_core.Edges.xy(8, 4),
            .bg_color = th.color(.field_bg, level),
            .bg_ref = theme.ref(.field_bg, level),
            .text_color = th.color(.field_text, level),
            .text_ref = theme.ref(.field_text, level),
            .border_color = th.color(.field_border, level),
            .border_ref = theme.ref(.field_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .text_input, .min_height = .{ .metric = .row_height }, .font = .font_compact, .radius = .{ .metric = .corner_radius } });
    const nid = tree.idOf(idx).?;
    _ = try mgr.attach(nid, props.tag, .{
        .text_input = .{ .max_len = props.max_len },
    });
    try skin.dress(tree, idx, props.class, &.{.{ idx, props.style }});
    try sync.bind(mgr, th, tree, nid, .text_input);
    return nid;
}

/// Looks of the parts of a `slider`.
pub const SliderStyle = struct {
    track: ?*const style.PartStyle = null,
    fill: ?*const style.PartStyle = null,
    label: ?*const style.PartStyle = null,
};

/// Configuration properties for `slider`.
pub const SliderProps = struct {
    value: f64 = 0.0,
    min: f64 = 0.0,
    max: f64 = 100.0,
    step: f64 = 0.0,
    precision: u8 = 2,
    disabled: bool = false,
    auto_update: bool = true,
    tag: []const u8 = "",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this widget only.
    style: SliderStyle = .{},
    /// `null` sits one level above the surrounding container surface.
    level: ?theme.SurfaceLevel = null,
};

/// Visual handles for a `PlumeSlider`.
pub const SliderVisualMeta = struct {
    root: ui_core.UiNodeId,
    fill_bar: ui_core.UiNodeId,
    label: ui_core.UiNodeId,
    precision: u8,
    level: theme.SurfaceLevel,
};

/// Creates a horizontal slider with filled progress bar and centered mono value label.
pub fn slider(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: SliderProps,
) !SliderVisualMeta {
    const level = props.level orelse theme.inheritedLevel(tree, parent);
    const root_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .custom,
        .focusable = true,
        .disabled = props.disabled,
        .cursor = .ew_resize,
        .style = .{
            .padding = 0,
            .clip_children = true,
            .bg_color = th.color(.slider_bg, level),
            .bg_ref = theme.ref(.slider_bg, level),
        },
    }, .{ .part = .slider_track, .min_height = .{ .metric = .row_height }, .radius = .{ .metric = .slider_radius } });

    const span = @max(@as(f64, 1e-6), props.max - props.min);
    const frac: f32 = @floatCast(std.math.clamp((props.value - props.min) / span, 0.0, 1.0));

    const fill_idx = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .width_spec = .{ .percent = frac * 100.0 },
            .padding = 0,
            .bg_color = th.color(.slider_bar, level),
            .bg_ref = theme.ref(.slider_bar, level),
        },
    }, .{ .part = .slider_fill, .min_height = .{ .metric = .row_height }, .height = .{ .metric = .row_height }, .radius = .{ .metric = .slider_radius }, .corners = .left });

    var buf: [32]u8 = undefined;
    const val_str = std.fmt.bufPrint(&buf, "{d:.2}", .{props.value}) catch "0.00";

    const lbl_idx = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .label,
        .pickable = false,
        .text = val_str,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .width_spec = .{ .percent = 100.0 },
            .padding = 0,
            .text_align = .center,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = th.color(.slider_text, level),
            .text_ref = theme.ref(.slider_text, level),
        },
    }, .{ .part = .slider_label, .min_height = .{ .metric = .row_height }, .height = .{ .metric = .row_height }, .font = .font_small });

    const root_id = tree.idOf(root_idx).?;
    _ = try mgr.attach(root_id, props.tag, .{
        .slider = .{
            .value = props.value,
            .range = .{ .min = props.min, .max = props.max },
            .step = props.step,
            .auto_update = props.auto_update,
        },
    });

    const meta: SliderVisualMeta = .{
        .root = root_id,
        .fill_bar = tree.idOf(fill_idx).?,
        .label = tree.idOf(lbl_idx).?,
        .precision = props.precision,
        .level = level,
    };
    try skin.dress(tree, root_idx, props.class, &.{
        .{ root_idx, props.style.track },
        .{ fill_idx, props.style.fill },
        .{ lbl_idx, props.style.label },
    });
    try sync.bind(mgr, th, tree, meta.root, .{ .slider = meta });
    return meta;
}

/// Synchronizes slider fill width and formatted label text with `WidgetManager` state.
pub fn syncSlider(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    meta: SliderVisualMeta,
) void {
    const b = mgr.findByNode(meta.root) orelse return;
    if (b.behavior != .slider) return;
    const sl = b.behavior.slider;
    const r_idx = tree.resolveId(meta.root) orelse return;
    const f_idx = tree.resolveId(meta.fill_bar) orelse return;
    const l_idx = tree.resolveId(meta.label) orelse return;

    const span = @max(@as(f64, 1e-6), sl.range.max - sl.range.min);
    const frac: f32 = @floatCast(std.math.clamp((sl.value - sl.range.min) / span, 0.0, 1.0));
    var s: skin.States = .of(&tree.nodes.items[r_idx]);
    s.pressed = s.pressed or sl.dragging;
    const height = tree.nodes.items[r_idx].layout.height;
    const level = meta.level;

    const nodes = [_]usize{ r_idx, f_idx, l_idx };
    const key = std.hash.int((@as(u64, @as(u32, @bitCast(frac))) << 32) | @as(u32, @bitCast(height)));
    var same = true;
    for (nodes) |i| same = same and skin.steady(tree, i, s, key);
    if (!same) {
        skin.open(tree, r_idx);
        skin.open(tree, f_idx);
        skin.open(tree, l_idx);
        tree.nodes.items[f_idx].style.width_spec = .{ .percent = frac * 100.0 };
        if (height > 0) {
            for ([_]usize{ f_idx, l_idx }) |child| {
                tree.nodes.items[child].style.height = height;
                tree.nodes.items[child].style.min_height = height;
            }
        }
        skin.paint(tree, r_idx, th, .bg, if (s.disabled) .slider_bg_disabled else if (s.pressed) .slider_bg_pressed else if (s.hovered) .slider_bg_hover else .slider_bg, level);
        skin.paint(tree, f_idx, th, .bg, if (s.disabled) .slider_bar_disabled else if (s.pressed) .slider_bar_pressed else if (s.hovered) .slider_bar_hover else .slider_bar, level);
        skin.paint(tree, l_idx, th, .text, if (s.disabled) .slider_text_disabled else if (s.pressed or s.hovered) .slider_text_hover else .slider_text, level);
        if (s.disabled) {
            skin.emphasize(tree, r_idx, &.{.bg});
            skin.emphasize(tree, f_idx, &.{.bg});
            skin.emphasize(tree, l_idx, &.{.text});
        }
        skin.close(tree, r_idx, s);
        skin.close(tree, f_idx, s);
        skin.close(tree, l_idx, s);
        for (nodes) |i| skin.settle(tree, i, key);
    }

    var buf: [64]u8 = undefined;
    const txt = switch (meta.precision) {
        0 => std.fmt.bufPrint(&buf, "{d:.0}", .{sl.value}),
        1 => std.fmt.bufPrint(&buf, "{d:.1}", .{sl.value}),
        2 => std.fmt.bufPrint(&buf, "{d:.2}", .{sl.value}),
        3 => std.fmt.bufPrint(&buf, "{d:.3}", .{sl.value}),
        else => std.fmt.bufPrint(&buf, "{d:.4}", .{sl.value}),
    } catch std.fmt.bufPrint(&buf, "{e}", .{sl.value}) catch "";
    tree.setNodeText(l_idx, txt) catch {};
}

/// Looks of the parts of a `numberInput`.
pub const NumberInputStyle = struct {
    frame: ?*const style.PartStyle = null,
    sigil: ?*const style.PartStyle = null,
    label: ?*const style.PartStyle = null,
    value: ?*const style.PartStyle = null,
    stepper: ?*const style.PartStyle = null,
};

/// Configuration properties for `numberInput`.
pub const NumberInputProps = struct {
    value: ui_widgets.events.NumericValue = .{ .f32 = 0.0 },
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    step: f64 = 0.05,
    /// Decimal places shown, in display units.
    precision: u8 = 3,
    /// Range for dragging, the arrow keys and the step buttons. Typing may go beyond it, up to
    /// `min` and `max`.
    soft_min: ?f64 = null,
    soft_max: ?f64 = null,
    /// Round dragged and stepped values to multiples of `step`.
    snap_to_step: bool = false,
    /// Continue at the other end when the value passes `min` or `max`.
    wrap: bool = false,
    /// Unit shown after the number. `min`, `max` and `step` stay in units of `value`.
    units: ui_widgets.events.NumericUnits = .{},
    disabled: bool = false,
    sigil_color: ?tokens.ThemeToken = null,
    axis_label: []const u8 = "",
    width_spec: ?ui_core.SizeSpec = null,
    tag: []const u8 = "",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this widget only.
    style: NumberInputStyle = .{},
    /// `null` sits one level above the surrounding container surface.
    level: ?theme.SurfaceLevel = null,
};

/// Creates a numeric input field supporting drag-scrubbing and click-to-edit.
pub fn numberInput(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    props: NumberInputProps,
) !ui_core.UiNodeId {
    const level = props.level orelse theme.inheritedLevel(tree, parent);
    const row_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .width_spec = props.width_spec,
            .padding = 1,
            .gap = 0,
            .clip_children = true,
            .bg_color = th.color(.field_bg, level),
            .bg_ref = theme.ref(.field_bg, level),
            .border_color = th.color(.field_border, level),
            .border_ref = theme.ref(.field_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .number_frame, .min_height = .{ .metric = .row_height }, .radius = .{ .metric = .corner_radius } });

    var sigil_idx: ?usize = null;
    if (props.sigil_color) |sig_tok| {
        sigil_idx = try skin.create(tree, th, row_idx, .{
            .id = "",
            .kind = .panel,
            .style = .{
                .width = 4,
                .padding = 0,
                .bg_color = th.color(sig_tok, level),
                .bg_ref = theme.ref(sig_tok, level),
            },
        }, .{ .part = .number_sigil, .min_height = .{ .metric = .row_height, .add = -2 } });
    }

    var label_idx: ?usize = null;
    if (props.axis_label.len > 0) {
        label_idx = try skin.create(tree, th, row_idx, .{
            .id = "",
            .kind = .label,
            .text = props.axis_label,
            .style = .{
                .width = 20,
                .padding_edges = ui_core.Edges.xy(4, 3),
                .text_align = .center,
                .bg_color = th.color(.button_bg, level),
                .bg_ref = theme.ref(.button_bg, level),
                .text_color = th.color(.text_main, level),
                .text_ref = theme.ref(.text_main, level),
            },
        }, .{ .part = .number_label, .min_height = .{ .metric = .row_height, .add = -2 }, .font = .font_small });
    }

    var buf: [96]u8 = undefined;
    const val_str = formatNumeric(props.value, props.precision, props.units, &buf);

    const val_idx = try skin.create(tree, th, row_idx, .{
        .id = "",
        .kind = .custom,
        .text = val_str,
        .focusable = true,
        .disabled = props.disabled,
        .cursor = if (props.disabled) .default else .ew_resize,
        .style = .{
            .width_spec = .{ .grow = 1.0 },
            .padding_edges = ui_core.Edges.xy(14, 3),
            .text_align = .center,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = th.color(.field_text, level),
            .text_ref = theme.ref(.field_text, level),
        },
    }, .{ .part = .number_value, .min_height = .{ .metric = .row_height, .add = -2 }, .font = .font_compact });

    const val_id = tree.idOf(val_idx).?;

    // Hover stepper buttons ('<' and '>') with pointer cursor.
    const dec_idx = try skin.create(tree, th, val_idx, .{
        .id = "",
        .kind = .custom,
        .disabled = props.disabled,
        .cursor = .pointer,
        .style = .{
            .icon_ref = theme.ref(.text_dim, level),
            .position = .absolute,
            .left = 2,
            .top = 4,
            .width = 14,
            .height = 14,
            .min_height = 14,
            .padding = 0,
            .visible = false,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = .{
            .icon = .{
                .kind = .chevron_left,
                .size = 10,
                .color = th.color(.text_dim, level),
            },
        },
    }, .{ .part = .number_stepper });
    const inc_idx = try skin.create(tree, th, val_idx, .{
        .id = "",
        .kind = .custom,
        .disabled = props.disabled,
        .cursor = .pointer,
        .style = .{
            .icon_ref = theme.ref(.text_dim, level),
            .position = .absolute,
            .right = 2,
            .top = 4,
            .width = 14,
            .height = 14,
            .min_height = 14,
            .padding = 0,
            .visible = false,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = .{
            .icon = .{
                .kind = .chevron_right,
                .size = 10,
                .color = th.color(.text_dim, level),
            },
        },
    }, .{ .part = .number_stepper });

    _ = try mgr.attach(val_id, props.tag, .{
        .number_input = .{
            .value = props.value,
            .range = .{ .min = props.min, .max = props.max },
            .step = props.step,
            .precision = props.precision,
            .soft_range = if (props.soft_min != null or props.soft_max != null)
                .{ .min = props.soft_min orelse props.min, .max = props.soft_max orelse props.max }
            else
                null,
            .snap_to_step = props.snap_to_step,
            .wrap = props.wrap,
            .units = props.units,
        },
    });
    _ = try mgr.attach(tree.idOf(dec_idx).?, "", .{ .number_stepper = .{ .target_input = val_id, .dir = -1 } });
    _ = try mgr.attach(tree.idOf(inc_idx).?, "", .{ .number_stepper = .{ .target_input = val_id, .dir = 1 } });
    try skin.dress(tree, row_idx, props.class, &.{
        .{ row_idx, props.style.frame },
        .{ sigil_idx orelse row_idx, if (sigil_idx != null) props.style.sigil else null },
        .{ label_idx orelse row_idx, if (label_idx != null) props.style.label else null },
        .{ val_idx, props.style.value },
        .{ dec_idx, props.style.stepper },
        .{ inc_idx, props.style.stepper },
    });
    try sync.bind(mgr, th, tree, val_id, .number_input);
    return val_id;
}

/// Synchronizes a `TextInput` hover and focus border highlight.
pub fn syncTextInput(tree: *ui_core.UiTree, th: *const theme.UiTheme, node_id: ui_core.UiNodeId) void {
    const idx = tree.resolveId(node_id) orelse return;
    const s: skin.States = .of(&tree.nodes.items[idx]);
    if (skin.steady(tree, idx, s, 4)) return;
    const level = skin.levelOf(tree, idx);
    skin.open(tree, idx);
    skin.paint(tree, idx, th, .bg, if (s.disabled) .button_bg_disabled else if (s.hovered) .field_bg_hover else .field_bg, level);
    skin.paint(tree, idx, th, .text, if (s.disabled) .field_text_disabled else .field_text, level);
    skin.paint(tree, idx, th, .border, if (s.focused) .field_border_focus else if (s.hovered and !s.disabled) .field_border_hover else .field_border, level);
    if (s.disabled) skin.emphasize(tree, idx, &.{ .bg, .text });
    if (s.focused) skin.emphasizeFocus(tree, idx);
    skin.close(tree, idx, s);
    skin.settle(tree, idx, 4);
}

/// Synchronizes a `NumberInput` display string and editing/hover highlight.
pub fn syncNumberInput(tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, th: *const theme.UiTheme, node_id: ui_core.UiNodeId) void {
    const b = mgr.findByNode(node_id) orelse return;
    if (b.behavior != .number_input) return;
    const ni = &b.behavior.number_input;
    const idx = tree.resolveId(node_id) orelse return;
    const level = skin.levelOf(tree, idx);
    const children = tree.nodes.items[idx].children.items;

    var s: skin.States = .of(&tree.nodes.items[idx]);
    for (children) |child| s.hovered = s.hovered or tree.nodes.items[child].hovered;
    s.pressed = ni.mode == .dragging;
    s.focused = ni.mode == .editing;
    const hot = s.hovered and !s.disabled;

    const height = tree.nodes.items[idx].layout.height;
    for (children) |child| {
        tree.setVisibility(child, hot and ni.mode == .idle);
        const node = &tree.nodes.items[child];
        node.disabled = s.disabled;
        const own: skin.States = .{ .hovered = node.hovered, .pressed = node.pressed, .disabled = s.disabled };
        if (!skin.steady(tree, child, own, 5)) {
            skin.open(tree, child);
            skin.paint(tree, child, th, .icon, if (own.hovered) .text_main else .text_dim, level);
            skin.close(tree, child, own);
            skin.settle(tree, child, 5);
        }
        const top = @max(0, (height - (tree.nodes.items[child].style.height orelse 14)) * 0.5);
        if (height > 0) setTop(tree, child, top);
    }

    if (!skin.steady(tree, idx, s, 5)) {
        skin.open(tree, idx);
        skin.paint(tree, idx, th, .text, if (s.disabled) .field_text_disabled else .field_text, level);
        if (s.disabled) skin.emphasize(tree, idx, &.{.text});
        skin.close(tree, idx, s);
        skin.settle(tree, idx, 5);
    }

    if (tree.nodes.items[idx].parent) |frame| {
        if (!skin.steady(tree, frame, s, 5)) {
            skin.open(tree, frame);
            skin.paint(tree, frame, th, .bg, if (s.disabled) .button_bg_disabled else if (hot and !s.focused) .field_bg_hover else .field_bg, level);
            skin.paint(tree, frame, th, .border, if (s.focused) .field_border_focus else if (hot) .field_border_hover else .field_border, level);
            if (s.disabled) skin.emphasize(tree, frame, &.{.bg});
            if (s.focused) skin.emphasizeFocus(tree, frame);
            skin.close(tree, frame, s);
            skin.settle(tree, frame, 5);
        }
        for (tree.nodes.items[frame].children.items) |part| {
            if (part == idx) continue;
            if (skin.steady(tree, part, s, 5)) continue;
            skin.open(tree, part);
            skin.close(tree, part, s);
            skin.settle(tree, part, 5);
        }
    }
    if (ni.mode == .editing) return;
    var buf: [96]u8 = undefined;
    const txt = formatNumeric(ni.value, ni.precision, ni.units, &buf);
    if (!std.mem.eql(u8, tree.nodes.items[idx].text, txt)) {
        tree.setNodeText(idx, txt) catch {};
    }
}

/// Writes a value the way a numeric input shows it.
fn formatNumeric(val: ui_widgets.events.NumericValue, precision: u8, units: ui_widgets.events.NumericUnits, buf: []u8) []const u8 {
    const whole = val == .i32 or val == .i64;
    if (whole and units.scale == 1) {
        return switch (val) {
            inline .i32, .i64 => |v| std.fmt.bufPrint(buf, "{d}{s}", .{ v, units.suffix }) catch "0",
            else => unreachable,
        };
    }
    const f = val.asF64() * units.scale;
    // Beyond this magnitude integers are not exact and `@intFromFloat` would trap.
    if (!std.math.isFinite(f) or @abs(f) >= 1e15) {
        return std.fmt.bufPrint(buf, "{e}{s}", .{ f, units.suffix }) catch "0";
    }
    if (@abs(f - @round(f)) < 1e-5) {
        return std.fmt.bufPrint(buf, "{d}{s}", .{ @as(i64, @intFromFloat(@round(f))), units.suffix }) catch "0";
    }
    const digits: usize = std.math.clamp(precision, 1, 12);
    return std.fmt.bufPrint(buf, "{d:.[2]}{s}", .{ f, units.suffix, digits }) catch "0";
}

/// Creates a 3-component `X / Y / Z` property row with color-coded axis sigils.
pub fn vec3Input(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    value: [3]f32,
    tag_x: []const u8,
    tag_y: []const u8,
    tag_z: []const u8,
    level: theme.SurfaceLevel,
) ![3]ui_core.UiNodeId {
    const row = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .padding = 0,
            .gap = 6,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{ .min_height = .{ .metric = .row_height } });
    const x_id = try numberInput(tree, mgr, th, row, .{
        .value = .{ .f32 = value[0] },
        .sigil_color = .axis_x,
        .axis_label = "X",
        .width_spec = .{ .grow = 1.0 },
        .tag = tag_x,
        .level = level,
    });
    const y_id = try numberInput(tree, mgr, th, row, .{
        .value = .{ .f32 = value[1] },
        .sigil_color = .axis_y,
        .axis_label = "Y",
        .width_spec = .{ .grow = 1.0 },
        .tag = tag_y,
        .level = level,
    });
    const z_id = try numberInput(tree, mgr, th, row, .{
        .value = .{ .f32 = value[2] },
        .sigil_color = .axis_z,
        .axis_label = "Z",
        .width_spec = .{ .grow = 1.0 },
        .tag = tag_z,
        .level = level,
    });
    return .{ x_id, y_id, z_id };
}

/// Creates a multiline `Textarea` with vertical scroll and `Enter` newline support.
pub fn textarea(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    initial_text: []const u8,
    height_px: f32,
    max_len: usize,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !ui_core.UiNodeId {
    const idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .textbox,
        .text = initial_text,
        .focusable = true,
        .scrollable = true,
        .cursor = .text,
        .style = .{
            .height = height_px,
            .min_height = height_px,
            .padding = 6,
            .text_align = .left,
            .bg_color = th.color(.field_bg, level),
            .bg_ref = theme.ref(.field_bg, level),
            .text_color = th.color(.field_text, level),
            .text_ref = theme.ref(.field_text, level),
            .border_color = th.color(.field_border, level),
            .border_ref = theme.ref(.field_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .textarea, .font = .font_medium, .radius = .{ .metric = .corner_radius } });
    const nid = tree.idOf(idx).?;
    _ = try mgr.attach(nid, tag, .{
        .text_input = .{
            .max_len = max_len,
            .multiline = true,
        },
    });
    try sync.bind(mgr, th, tree, nid, .text_input);
    return nid;
}

/// Handles for a searchable `Combobox` (trigger button + search box + filtered option buttons).
pub const ComboboxHandles = struct {
    trigger: ui_core.UiNodeId,
    popup: ui_core.UiNodeId,
    search_input: ui_core.UiNodeId,
    option_nodes: [ComboboxHandles.max_options]?ui_core.UiNodeId = @splat(null),

    option_count: usize = 0,
    selected_idx: usize = 0,

    /// Maximum number of options a combobox can hold; `comboboxEx` returns `error.TooManyOptions`
    /// beyond it instead of silently dropping the rest.
    pub const max_options: usize = 32;
};

/// Looks of the parts of a combobox.
pub const ComboboxStyle = struct {
    trigger: ?*const style.PartStyle = null,
    popup: ?*const style.PartStyle = null,
    search: ?*const style.PartStyle = null,
    option: ?*const style.PartStyle = null,
};

/// Configuration options for `comboboxEx`.
pub const ComboboxOptions = struct {
    search_placeholder: []const u8 = "Search...",
    /// Style class for the rules of `StyleSheet.setClass`.
    class: []const u8 = "",
    /// Look of this combobox only.
    style: ComboboxStyle = .{},
};

/// Creates a searchable `Combobox` (up to 32 options) with real-time case-insensitive filtering.
pub fn combobox(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    options: []const []const u8,
    selected_idx: usize,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !ComboboxHandles {
    return comboboxEx(tree, mgr, th, parent, options, selected_idx, .{}, tag, level);
}

/// Creates a searchable `Combobox` with customizable `ComboboxOptions`.
pub fn comboboxEx(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    options: []const []const u8,
    selected_idx: usize,
    opts: ComboboxOptions,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !ComboboxHandles {
    if (options.len > ComboboxHandles.max_options) return error.TooManyOptions;
    const initial = if (selected_idx < options.len) options[selected_idx] else "Select...";
    const trig_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .button,
        .text = initial,
        .focusable = true,
        .cursor = .pointer,
        .style = .{
            .padding_edges = ui_core.Edges.xy(8, 4),
            .text_align = .left,
            .bg_color = th.color(.button_bg, level),
            .bg_ref = theme.ref(.button_bg, level),
            .text_color = th.color(.button_text, level),
            .text_ref = theme.ref(.button_text, level),
            .border_color = th.color(.field_border, level),
            .border_ref = theme.ref(.field_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .combobox, .min_height = .{ .metric = .row_height }, .font = .font_medium, .radius = .{ .metric = .corner_radius } });
    const trig_id = tree.idOf(trig_idx).?;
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
        .paint_extra = .{ .icon = .{ .kind = .chevron_down, .size = 10, .color = th.color(.button_text, level) } },
    }, .{ .part = .icon });

    const popup_idx = try skin.create(tree, th, null, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .position = .absolute,
            .layer = .overlay,
            .visible = false,
            .width = 180,
            .padding = 4,
            .gap = 4,
            .bg_color = th.color(.menu_bg, .floating),
            .bg_ref = theme.ref(.menu_bg, .floating),
            .border_color = th.color(.menu_border, .floating),
            .border_ref = theme.ref(.menu_border, .floating),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .combobox_popup, .radius = .{ .metric = .corner_radius } });
    const popup_id = tree.idOf(popup_idx).?;
    skin.setOwner(tree, popup_idx, trig_idx);
    const search_id = try textInput(tree, mgr, th, popup_idx, .{
        .text = "",
        .placeholder = opts.search_placeholder,
        .tag = tag,
        .level = .floating,
    });
    if (tree.resolveId(search_id)) |s_idx| {
        tree.nodes.items[s_idx].style.padding_edges = .{ .left = 8, .right = 24, .top = 4, .bottom = 4 };
        skin.rebase(tree, s_idx);
        _ = try skin.create(tree, th, s_idx, .{
            .id = "",
            .kind = .custom,
            .pickable = false,
            .style = .{
                .icon_ref = theme.ref(.text_dim, .floating),
                .position = .absolute,
                .right = 7,
                .top = 6,
                .width = 12,
                .height = 12,
                .min_height = 12,
                .padding = 0,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            },
            .paint_extra = .{ .icon = .{ .kind = .search, .size = 12, .color = th.color(.text_dim, .floating) } },
        }, .{ .part = .icon });
    }
    const list_idx = try skin.create(tree, th, popup_idx, .{
        .id = "",
        .kind = .panel,
        .scrollable = true,
        .style = .{
            .direction = .column,
            .height = if (options.len > 5) 140 else @as(f32, @floatFromInt(@max(@as(usize, 1), options.len) * 26)),
            .padding = 0,
            .gap = 2,
            .clip_children = true,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});

    var handles = ComboboxHandles{
        .trigger = trig_id,
        .popup = popup_id,
        .search_input = search_id,
        .selected_idx = selected_idx,
    };
    const count = options.len;
    handles.option_count = count;
    for (0..count) |i| {
        const opt_idx = try skin.create(tree, th, list_idx, .{
            .id = "",
            .kind = .button,
            .text = options[i],
            .focusable = true,
            .cursor = .pointer,
            .style = .{
                .padding_edges = ui_core.Edges.xy(8, 4),
                .text_align = .left,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .text_color = th.color(.text_main, .floating),
                .text_ref = theme.ref(.text_main, .floating),
            },
        }, .{ .part = .combobox_option, .min_height = .{ .metric = .row_height }, .font = .font_medium });
        const oid = tree.idOf(opt_idx).?;
        handles.option_nodes[i] = oid;
        _ = try mgr.attach(oid, tag, .{ .menu_item = .{ .popup_node = popup_id, .select_trigger = trig_id } });
        if (opts.style.option) |option| try skin.setStyle(tree, oid, option.*);
    }

    try skin.dress(tree, trig_idx, opts.class, &.{
        .{ trig_idx, opts.style.trigger },
        .{ popup_idx, opts.style.popup },
        .{ tree.resolveId(search_id).?, opts.style.search },
    });
    try sync.bind(mgr, th, tree, trig_id, .{ .surface = .{
        .level = level,
        .bg = .button_bg,
        .bg_hover = .button_bg_hover,
        .bg_pressed = .button_bg_pressed,
        .border = .field_border,
        .border_hover = .field_border_hover,
    } });
    for (handles.option_nodes[0..count]) |option| {
        try sync.bind(mgr, th, tree, option.?, .{ .surface = option_surface });
    }
    _ = try mgr.attach(trig_id, tag, .{ .menu_trigger = .{ .popup_node = popup_id } });
    _ = try mgr.attach(popup_id, "", .{ .popover = .{ .anchor = trig_id, .match_anchor_width = true } });
    return handles;
}

const option_surface: sync.Surface = .{ .level = .floating, .bg_hover = .item_hover, .bg_selected = .item_selected };

/// Filters `Combobox` options by `search_input` text and tracks selection index.
pub fn syncCombobox(tree: *ui_core.UiTree, mgr: *const ui_widgets.WidgetManager, th: *const theme.UiTheme, cb: *ComboboxHandles) void {
    const query = if (tree.resolveId(cb.search_input)) |si| tree.nodes.items[si].text else "";
    for (0..cb.option_count) |i| {
        if (cb.option_nodes[i]) |oid| {
            if (tree.resolveId(oid)) |oi| {
                const txt = tree.nodes.items[oi].text;
                tree.setVisibility(oi, containsInsensitive(txt, query));
                var s: skin.States = .of(&tree.nodes.items[oi]);
                s.hovered = s.hovered or s.focused;
                skin.open(tree, oi);
                skin.paint(tree, oi, th, .bg, if (s.hovered) .item_hover else null, .floating);
                skin.close(tree, oi, s);
            }
        }
    }
    for (mgr.eventsSlice()) |ev| {
        if (ev.payload != .activate) continue;
        for (0..cb.option_count) |i| {
            if (cb.option_nodes[i]) |oid| {
                if (std.meta.eql(ev.node, oid)) cb.selected_idx = i;
            }
        }
    }
}

fn containsInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        var match = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[start + j]) != std.ascii.toLower(needle[j])) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

/// Visual handles for a dual-thumb `RangeSlider`.
pub const RangeSliderHandles = struct {
    root: ui_core.UiNodeId,
    fill: ui_core.UiNodeId,
    min_thumb: ui_core.UiNodeId,
    max_thumb: ui_core.UiNodeId,
};

/// Creates a 2-thumb `[min, max]` `RangeSlider`.
pub fn rangeSlider(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    min_val: f64,
    max_val: f64,
    range_min: f64,
    range_max: f64,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !RangeSliderHandles {
    const h: f32 = 16.0;
    const root_idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .custom,
        .focusable = true,
        .cursor = .ew_resize,
        .style = .{
            .height = h,
            .min_height = h,
            .padding = 0,
            .bg_color = th.color(.slider_bg, level),
            .bg_ref = theme.ref(.slider_bg, level),
        },
    }, .{ .part = .range_track, .radius = .{ .metric = .corner_radius } });
    const fill_idx = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .width = 40,
            .height = h,
            .min_height = h,
            .padding = 0,
            .bg_color = th.color(.slider_bar, level),
            .bg_ref = theme.ref(.slider_bar, level),
        },
    }, .{ .part = .range_fill });
    const min_t = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 1,
            .width = 10,
            .height = h - 2,
            .min_height = h - 2,
            .padding = 0,
            .bg_color = th.color(.range_handle_bg, level),
            .bg_ref = theme.ref(.range_handle_bg, level),
            .border_color = th.color(.range_handle_border, level),
            .border_ref = theme.ref(.range_handle_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .range_handle, .radius = .{ .metric = .detail_radius } });
    const max_t = try skin.create(tree, th, root_idx, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 1,
            .width = 10,
            .height = h - 2,
            .min_height = h - 2,
            .padding = 0,
            .bg_color = th.color(.range_handle_bg, level),
            .bg_ref = theme.ref(.range_handle_bg, level),
            .border_color = th.color(.range_handle_border, level),
            .border_ref = theme.ref(.range_handle_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .range_handle, .radius = .{ .metric = .detail_radius } });
    const root_id = tree.idOf(root_idx).?;
    const fill_id = tree.idOf(fill_idx).?;
    const min_id = tree.idOf(min_t).?;
    const max_id = tree.idOf(max_t).?;
    _ = try mgr.attach(root_id, tag, .{
        .range_slider = .{
            .min_val = min_val,
            .max_val = max_val,
            .range = .{ .min = range_min, .max = range_max },
            .min_thumb = min_id,
            .max_thumb = max_id,
            .fill_node = fill_id,
        },
    });
    const meta: RangeSliderHandles = .{ .root = root_id, .fill = fill_id, .min_thumb = min_id, .max_thumb = max_id };
    try sync.bind(mgr, th, tree, meta.root, .{ .range_slider = meta });
    return meta;
}

/// Synchronizes `RangeSlider` fill bar and thumb positions.
pub fn syncRangeSlider(tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, rs: RangeSliderHandles) void {
    const b = mgr.findByNode(rs.root) orelse return;
    if (b.behavior != .range_slider) return;
    const st = b.behavior.range_slider;
    const r_idx = tree.resolveId(rs.root) orelse return;
    const f_idx = tree.resolveId(rs.fill) orelse return;
    const min_idx = tree.resolveId(rs.min_thumb) orelse return;
    const max_idx = tree.resolveId(rs.max_thumb) orelse return;

    const span = @max(@as(f64, 1e-6), st.range.max - st.range.min);
    const t0: f32 = @floatCast(std.math.clamp((st.min_val - st.range.min) / span, 0.0, 1.0));
    const t1: f32 = @floatCast(std.math.clamp((st.max_val - st.range.min) / span, 0.0, 1.0));
    const w = tree.nodes.items[r_idx].layout.width;
    const travel = @max(@as(f32, 0.0), w - 10.0);
    const x0 = t0 * travel;
    const x1 = t1 * travel;
    const s: skin.States = .of(&tree.nodes.items[r_idx]);
    const th = skin.inheritedTheme(tree, r_idx);
    const level = skin.levelOf(tree, r_idx);
    const height = tree.nodes.items[r_idx].layout.height;
    for ([_]usize{ r_idx, f_idx, min_idx, max_idx }) |i| skin.open(tree, i);
    setLeft(tree, min_idx, x0);
    setLeft(tree, max_idx, x1);
    setLeft(tree, f_idx, x0 + 5.0);
    tree.nodes.items[f_idx].style.width = @max(@as(f32, 0.0), x1 - x0);
    if (height > 2) {
        for ([_]usize{ f_idx, min_idx, max_idx }, [_]f32{ height, height - 2, height - 2 }) |i, h| {
            tree.nodes.items[i].style.height = h;
            tree.nodes.items[i].style.min_height = h;
        }
    }
    if (th) |own| {
        skin.paint(tree, r_idx, own, .bg, if (s.disabled) .slider_bg_disabled else if (s.pressed) .slider_bg_pressed else if (s.hovered) .slider_bg_hover else .slider_bg, level);
        skin.paint(tree, f_idx, own, .bg, if (s.disabled) .slider_bar_disabled else if (s.pressed) .slider_bar_pressed else if (s.hovered) .slider_bar_hover else .slider_bar, level);
    }
    if (s.disabled) {
        skin.emphasize(tree, r_idx, &.{.bg});
        skin.emphasize(tree, f_idx, &.{.bg});
    }
    for ([_]usize{ r_idx, f_idx, min_idx, max_idx }) |i| skin.close(tree, i, s);
}

fn setTop(tree: *ui_core.UiTree, idx: usize, top: f32) void {
    if (tree.nodes.items[idx].style.top == top) return;
    tree.nodes.items[idx].style.top = top;
    tree.markLayoutDirty();
}

fn setLeft(tree: *ui_core.UiTree, idx: usize, left: f32) void {
    if (tree.nodes.items[idx].style.left == left) return;
    tree.nodes.items[idx].style.left = left;
    tree.markLayoutDirty();
}

/// Creates a `KeybindInput` button that captures a shortcut (`Press a key...` -> `Ctrl+Shift+P`).
pub fn keybindInput(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    initial_label: []const u8,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !ui_core.UiNodeId {
    const idx = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .button,
        .text = initial_label,
        .focusable = true,
        .cursor = .pointer,
        .style = .{
            .padding_edges = ui_core.Edges.xy(10, 4),
            .text_align = .center,
            .bg_color = th.color(.field_bg, level),
            .bg_ref = theme.ref(.field_bg, level),
            .text_color = th.color(.text_accent, level),
            .text_ref = theme.ref(.text_accent, level),
            .border_color = th.color(.field_border, level),
            .border_ref = theme.ref(.field_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .keybind, .min_height = .{ .metric = .row_height }, .font = .font_small, .radius = .{ .metric = .corner_radius } });
    const nid = tree.idOf(idx).?;
    _ = try mgr.attach(nid, tag, .{ .keybind_input = .{} });
    try sync.bind(mgr, th, tree, nid, .{ .surface = .{
        .level = level,
        .bg = .field_bg,
        .bg_hover = .field_bg_hover,
        .border = .field_border,
        .border_hover = .field_border_hover,
        .focus_border = true,
    } });
    return nid;
}
