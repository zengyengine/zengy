//! Display Elements (Labels, Vector Icons, Badges, Chips, Alerts, Separators & Progress/Spinners) for `ui-plume` (`official.ui.plume`).

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("theme.zig");
const tokens = @import("tokens.zig");
const skin = @import("skin.zig");
const rounded = @import("rounded_corners.zig");

/// Text emphasis variants for `label`.
pub const LabelTone = enum {
    main,
    dim,
    accent,
    small,
};

/// Creates a themed text label node.
pub fn label(
    tree: *ui_core.UiTree,
    parent: ?usize,
    th: *const theme.UiTheme,
    level: theme.SurfaceLevel,
    text: []const u8,
    tone: LabelTone,
) !usize {
    const token: tokens.ThemeToken = switch (tone) {
        .main, .small => .text_main,
        .dim => .text_dim,
        .accent => .text_accent,
    };
    return skin.create(tree, th, parent, .{
        .id = "",
        .kind = .label,
        .text = text,
        .style = .{
            .padding = 0,
            .min_height = 16,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = th.color(token, level),
            .text_ref = theme.ref(token, level),
        },
    }, .{ .part = .label, .font = if (tone == .small) .font_small else .font_medium });
}

/// Creates a themed geometric vector icon node.
pub fn icon(
    tree: *ui_core.UiTree,
    parent: ?usize,
    th: *const theme.UiTheme,
    level: theme.SurfaceLevel,
    kind: graphics.IconKind,
    size_px: f32,
) !usize {
    return skin.create(tree, th, parent, .{
        .id = "",
        .kind = .custom,
        .style = .{
            .icon_ref = theme.ref(.text_main, level),
            .width = size_px,
            .height = size_px,
            .min_height = size_px,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = .{
            .icon = .{
                .kind = kind,
                .size = size_px,
                .color = th.color(.text_main, level),
            },
        },
    }, .{ .part = .icon });
}

/// Shows `shape` instead of the built-in icon of `node`: an `icon`, an icon button, or the icon part
/// of another widget. `null` returns to the built-in one.
pub fn setIconShape(tree: *ui_core.UiTree, node: ui_core.UiNodeId, shape: ?ui_core.IconShape) !void {
    const idx = tree.resolveId(node) orelse return error.InvalidNode;
    if (tree.nodes.items[idx].paint_extra != .icon) return error.NodeHasNoIcon;
    tree.nodes.items[idx].paint_extra.icon.shape = shape;
    tree.markPaintDirty();
}

/// Creates a themed icon from a shape, such as `svg.Icon.shape`.
pub fn shapeIcon(
    tree: *ui_core.UiTree,
    parent: ?usize,
    th: *const theme.UiTheme,
    level: theme.SurfaceLevel,
    shape: ui_core.IconShape,
    size_px: f32,
) !usize {
    const idx = try icon(tree, parent, th, level, .file, size_px);
    try setIconShape(tree, tree.idOf(idx).?, shape);
    return idx;
}

/// Visual tone for `badge`, `chip`, and `alert`.
pub const StatusTone = theme.StatusTone;

const ToneStyle = struct {
    bg: graphics.Color,
    border: graphics.Color,
    fg: graphics.Color,
    bg_ref: u32,
    border_ref: u32,
    fg_ref: u32,
};

fn toneColors(th: *const theme.UiTheme, level: theme.SurfaceLevel, tone: StatusTone) ToneStyle {
    return .{
        .bg = th.toneColor(tone, .bg, level),
        .border = th.toneColor(tone, .border, level),
        .fg = th.toneColor(tone, .fg, level),
        .bg_ref = theme.toneRef(tone, .bg, level),
        .border_ref = theme.toneRef(tone, .border, level),
        .fg_ref = theme.toneRef(tone, .fg, level),
    };
}

/// Creates a compact status badge (`v0.2.0`, `Running`, `3 Errors`).
pub fn badge(
    tree: *ui_core.UiTree,
    parent: ?usize,
    th: *const theme.UiTheme,
    level: theme.SurfaceLevel,
    text: []const u8,
    tone: StatusTone,
) !usize {
    const cols = toneColors(th, level, tone);
    const est_w = @as(f32, @floatFromInt(text.len)) * 7.5 + 16.0;
    const pill = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .width = est_w,
            .padding_edges = ui_core.Edges.xy(8, 2),
            .min_height = 20,
            .align_items = .center,
            .justify_content = .center,
            .bg_color = cols.bg,
            .bg_ref = cols.bg_ref,
            .border_color = cols.border,
            .border_ref = cols.border_ref,
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .badge, .radius = .{ .metric = .badge_radius } });
    _ = try skin.create(tree, th, pill, .{
        .id = "",
        .kind = .label,
        .pickable = false,
        .text = text,
        .style = .{
            .padding = 0,
            .min_height = 14,
            .text_align = .center,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = cols.fg,
            .text_ref = cols.fg_ref,
        },
    }, .{ .part = .badge_text, .font = .font_small });
    return pill;
}

/// Handles for a removable `chip` (root pill + `close_btn` node ID).
pub const ChipHandles = struct {
    root: usize,
    close_btn: ui_core.UiNodeId,
};

/// Creates a removable chip with a trailing Lucide `x` button emitting `.activate` under `tag`.
pub fn chip(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    level: theme.SurfaceLevel,
    text: []const u8,
    tone: StatusTone,
    tag: []const u8,
) !ChipHandles {
    const cols = toneColors(th, level, tone);
    const est_w = @as(f32, @floatFromInt(text.len)) * 7.5 + 32.0;
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .width = est_w,
            .padding_edges = ui_core.Edges.xy(8, 2),
            .gap = 6,
            .min_height = 20,
            .align_items = .center,
            .bg_color = cols.bg,
            .bg_ref = cols.bg_ref,
            .border_color = cols.border,
            .border_ref = cols.border_ref,
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .chip, .radius = .{ .metric = .badge_radius } });
    _ = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .label,
        .pickable = false,
        .text = text,
        .style = .{
            .padding = 0,
            .min_height = 14,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = cols.fg,
            .text_ref = cols.fg_ref,
        },
    }, .{ .part = .chip_text, .font = .font_small });
    const x_idx = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .button,
        .focusable = true,
        .cursor = .pointer,
        .style = .{
            .icon_ref = cols.fg_ref,
            .width = 14,
            .height = 14,
            .min_height = 14,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = .{ .icon = .{ .kind = .close_x, .size = 11, .color = cols.fg } },
    }, .{ .part = .button_plain });
    const x_id = tree.idOf(x_idx).?;
    _ = try mgr.attach(x_id, tag, .{ .button = .{} });
    return .{ .root = root, .close_btn = x_id };
}

/// Creates an inline `Alert` / `Callout` block with icon, title, and description.
pub fn alert(
    tree: *ui_core.UiTree,
    parent: ?usize,
    th: *const theme.UiTheme,
    level: theme.SurfaceLevel,
    tone: StatusTone,
    title: []const u8,
    description: []const u8,
) !usize {
    const cols = toneColors(th, level, tone);
    const box = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .padding = 8,
            .gap = 8,
            .align_items = .start,
            .bg_color = cols.bg,
            .bg_ref = cols.bg_ref,
            .border_color = cols.border,
            .border_ref = cols.border_ref,
            .border_widths = .{ 1, 1, 1, 3 },
        },
    }, .{ .part = .alert, .radius = .{ .metric = .corner_radius } });
    const icon_kind: graphics.IconKind = switch (tone) {
        .success => .check_circle,
        .warning, .danger => .alert_triangle,
        .neutral, .accent => .info,
    };
    _ = try skin.create(tree, th, box, .{
        .id = "",
        .kind = .custom,
        .pickable = false,
        .style = .{
            .icon_ref = cols.fg_ref,
            .width = 14,
            .height = 14,
            .min_height = 14,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
        .paint_extra = .{ .icon = .{ .kind = icon_kind, .size = 12, .color = cols.fg } },
    }, .{ .part = .alert_icon });
    const col = try skin.create(tree, th, box, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .width_spec = .{ .grow = 1.0 },
            .padding = 0,
            .gap = 2,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});
    _ = try skin.create(tree, th, col, .{
        .id = "",
        .kind = .label,
        .text = title,
        .style = .{
            .padding = 0,
            .min_height = 16,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .text_color = cols.fg,
            .text_ref = cols.fg_ref,
        },
    }, .{ .part = .alert_title, .font = .font_medium });
    if (description.len > 0) {
        _ = try skin.create(tree, th, col, .{
            .id = "",
            .kind = .label,
            .text = description,
            .style = .{
                .padding = 0,
                .min_height = 14,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .text_color = th.color(.text_dim, level),
                .text_ref = theme.ref(.text_dim, level),
            },
        }, .{ .part = .alert_text, .font = .font_small });
    }
    return box;
}

/// Creates a horizontal or vertical `Separator` with an optional centered label.
pub fn separator(
    tree: *ui_core.UiTree,
    parent: ?usize,
    th: *const theme.UiTheme,
    level: theme.SurfaceLevel,
    orientation: ui_widgets.events.ControlOrientation,
    opt_label: ?[]const u8,
) !usize {
    const line_col = th.color(.separator, level);
    const line_ref = theme.ref(.separator, level);
    if (orientation == .vertical) {
        return skin.create(tree, th, parent, .{
            .id = "",
            .kind = .panel,
            .style = .{
                .width = 1,
                .min_height = 16,
                .padding = 0,
                .bg_ref = line_ref,
                .bg_color = line_col,
            },
        }, .{ .part = .separator });
    }
    if (opt_label == null or opt_label.?.len == 0) {
        return skin.create(tree, th, parent, .{
            .id = "",
            .kind = .panel,
            .style = .{
                .height = 1,
                .min_height = 1,
                .padding = 0,
                .bg_ref = line_ref,
                .bg_color = line_col,
            },
        }, .{ .part = .separator });
    }
    const row = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .align_items = .center,
            .gap = 8,
            .padding = 0,
            .min_height = 16,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    }, .{});
    _ = try skin.create(tree, th, row, .{
        .id = "",
        .kind = .panel,
        .style = .{ .width_spec = .{ .grow = 1.0 }, .height = 1, .min_height = 1, .padding = 0, .bg_ref = line_ref, .bg_color = line_col },
    }, .{ .part = .separator });
    _ = try label(tree, row, th, level, opt_label.?, .dim);
    _ = try skin.create(tree, th, row, .{
        .id = "",
        .kind = .panel,
        .style = .{ .width_spec = .{ .grow = 1.0 }, .height = 1, .min_height = 1, .padding = 0, .bg_ref = line_ref, .bg_color = line_col },
    }, .{ .part = .separator });
    return row;
}

/// Visual handles for `progressBar`.
pub const ProgressBarHandles = struct {
    track: ui_core.UiNodeId,
    fill: ui_core.UiNodeId,
};

/// Creates a determinate/indeterminate progress bar.
pub fn progressBar(
    tree: *ui_core.UiTree,
    parent: ?usize,
    th: *const theme.UiTheme,
    level: theme.SurfaceLevel,
    progress_0_1: f32,
) !ProgressBarHandles {
    const track = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .height = 8,
            .min_height = 8,
            .padding = 0,
            .bg_color = th.color(.slider_bg, level),
            .bg_ref = theme.ref(.slider_bg, level),
            .border_color = th.color(.field_border, level),
            .border_ref = theme.ref(.field_border, level),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    }, .{ .part = .progress_track, .radius = .{ .metric = .corner_radius } });
    const fill = try skin.create(tree, th, track, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .width = 0,
            .height = 8,
            .min_height = 8,
            .padding = 0,
            .bg_color = th.color(.slider_bar, level),
            .bg_ref = theme.ref(.slider_bar, level),
        },
    }, .{ .part = .progress_fill, .radius = .{ .metric = .corner_radius } });
    tree.nodes.items[track].role = .progress_bar;
    const pb = ProgressBarHandles{
        .track = tree.idOf(track).?,
        .fill = tree.idOf(fill).?,
    };
    setProgress(tree, pb, progress_0_1);
    return pb;
}

/// Updates `progressBar` fill width for determinate progress in `[0, 1]`.
pub fn setProgress(tree: *ui_core.UiTree, pb: ProgressBarHandles, progress_0_1: f32) void {
    const f_idx = tree.resolveId(pb.fill) orelse return;
    const p = std.math.clamp(progress_0_1, 0.0, 1.0);
    tree.nodes.items[f_idx].style.left = 0;
    tree.nodes.items[f_idx].style.width_spec = .{ .percent = p * 100.0 };
    tree.markLayoutDirty();
}

/// Updates `progressBar` in indeterminate marquee mode using `phase_0_1` in `[0, 1)`.
pub fn setIndeterminateProgress(tree: *ui_core.UiTree, pb: ProgressBarHandles, phase_0_1: f32) void {
    const t_idx = tree.resolveId(pb.track) orelse return;
    const f_idx = tree.resolveId(pb.fill) orelse return;
    // Before the first layout the track width is unknown.
    const laid_out = tree.nodes.items[t_idx].layout.width;
    const track_w: f32 = if (laid_out > 0) laid_out else 120.0;
    const bar_w = track_w * 0.28;
    const travel = @max(@as(f32, 0.0), track_w - bar_w);
    tree.nodes.items[f_idx].style.left = @mod(phase_0_1, 1.0) * travel;
    tree.nodes.items[f_idx].style.width_spec = null;
    tree.nodes.items[f_idx].style.width = bar_w;
}

/// Visual handles for a compact activity `spinner`.
pub const SpinnerHandles = struct {
    track: ui_core.UiNodeId,
    dot: ui_core.UiNodeId,
    size_px: f32,
};

/// Creates a compact square activity spinner whose indicator orbits via `tickSpinner`.
pub fn spinner(
    tree: *ui_core.UiTree,
    parent: ?usize,
    th: *const theme.UiTheme,
    level: theme.SurfaceLevel,
    size_px: f32,
) !SpinnerHandles {
    const track = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .width = size_px,
            .height = size_px,
            .min_height = size_px,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .border_color = th.color(.field_border, level),
            .border_ref = theme.ref(.field_border, level),
            .border_widths = .{ 2, 2, 2, 2 },
            .corner_radii = rounded.RoundedCorners.all.toRadii(size_px * 0.5),
        },
    }, .{ .part = .spinner_track });
    const dot_sz = @max(@as(f32, 4.0), size_px * 0.28);
    const dot = try skin.create(tree, th, track, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .left = (size_px - dot_sz) * 0.5,
            .top = 0,
            .width = dot_sz,
            .height = dot_sz,
            .min_height = dot_sz,
            .padding = 0,
            .bg_color = th.color(.focus_ring, level),
            .bg_ref = theme.ref(.focus_ring, level),
            .corner_radii = rounded.RoundedCorners.all.toRadii(dot_sz * 0.5),
        },
    }, .{ .part = .spinner_dot });
    return .{ .track = tree.idOf(track).?, .dot = tree.idOf(dot).?, .size_px = size_px };
}

/// Advances `spinner` indicator position for `phase_0_1` in `[0, 1)`.
pub fn tickSpinner(tree: *ui_core.UiTree, sp: SpinnerHandles, phase_0_1: f32) void {
    const d_idx = tree.resolveId(sp.dot) orelse return;
    const dot_sz = @max(@as(f32, 4.0), sp.size_px * 0.28);
    const r = (sp.size_px - dot_sz) * 0.5;
    const angle = @mod(phase_0_1, 1.0) * std.math.tau;
    tree.nodes.items[d_idx].style.left = r + @cos(angle) * r;
    tree.nodes.items[d_idx].style.top = r + @sin(angle) * r;
}
