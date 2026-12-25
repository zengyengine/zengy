//! Contextual Two-Level Theme System (`official.ui.plume`).
//!
//! Resolves `ThemeToken` -> `SemanticToken` -> `graphics.Color` based on the
//! container's `SurfaceLevel` (`base`, `higher`, `highest`, `floating`).

const std = @import("std");
const ui_core = @import("ui_core");
const graphics = @import("graphics");
const color_math = @import("ui_widgets").color;
const palette = @import("palette.zig");
const tokens = @import("tokens.zig");
const style = @import("style.zig");

/// Surface elevation context propagated down container hierarchies.
pub const SurfaceLevel = enum(usize) {
    base = 0,
    higher = 1,
    highest = 2,
    floating = 3,
};

/// Sizes, corners, borders, fonts and spacing shared by all widgets. Change them in
/// `UiTheme.metrics`; existing widgets follow on the next frame.
pub const Metrics = struct {
    row_height: f32 = 24.0,
    header_height: f32 = 30.0,
    checkbox_size: f32 = 18.0,
    radio_size: f32 = 18.0,
    toggle_width: f32 = 32.0,
    toggle_height: f32 = 18.0,
    scrollbar_width: f32 = 8.0,
    /// Corners of buttons, fields, containers and popups.
    corner_radius: f32 = 0.0,
    slider_radius: f32 = 0.0,
    /// Corners of badges and chips.
    badge_radius: f32 = 4.0,
    /// Corners of small details such as scroll thumbs and colour wells.
    detail_radius: f32 = 3.0,
    /// Multiplies every built-in border width.
    border_width: f32 = 1.0,
    /// Multiplies every built-in padding and gap: below `1` is denser, above it is roomier.
    spacing: f32 = 1.0,
    /// Multiplies the size of every built-in icon.
    icon_scale: f32 = 1.0,
    /// Font sizes in units of `pixels_per_font_scale`.
    font_header: f32 = 2.25, // 18px
    font_medium: f32 = 2.0, // 16px
    font_compact: f32 = 1.875, // 15px
    font_small: f32 = 1.75, // 14px

    /// Value of the metric `id`.
    pub fn get(self: *const Metrics, id: MetricId) f32 {
        return switch (id) {
            inline else => |tag| @field(self, @tagName(tag)),
        };
    }
};

/// Names one value of `Metrics`.
pub const MetricId = std.meta.FieldEnum(Metrics);

/// Logical pixels per unit of `UiStyle.font_scale`.
pub const pixels_per_font_scale: f32 = 8.0;

/// Shown for a colour name that no style sheet defines.
pub const missing_color: graphics.Color = .{ .r = 1, .g = 0, .b = 1, .a = 1 };

const SEMANTIC_COUNT = @typeInfo(tokens.SemanticToken).@"enum".field_names.len;
const TOKEN_COUNT = @typeInfo(tokens.ThemeToken).@"enum".field_names.len;
const LEVEL_COUNT = @typeInfo(SurfaceLevel).@"enum".field_names.len;

/// Complete theme definition with contextual surface overrides.
pub const ThemeProps = struct {
    semantic_base: [SEMANTIC_COUNT]graphics.Color,
    semantic_overrides: [LEVEL_COUNT][SEMANTIC_COUNT]?graphics.Color,
    token_map: [TOKEN_COUNT]tokens.SemanticToken,
    /// Colours that replace the mapped semantic colour of single tokens.
    token_overrides: [TOKEN_COUNT]?graphics.Color = @splat(null),

    /// Resolves a `ThemeToken` for the given `SurfaceLevel`.
    pub fn resolve(self: *const ThemeProps, token: tokens.ThemeToken, level: SurfaceLevel) graphics.Color {
        if (self.token_overrides[@backingInt(token)]) |own| return own;
        return self.semantic(self.token_map[@backingInt(token)], level);
    }

    /// Resolves a `SemanticToken` for the given `SurfaceLevel`.
    pub fn semantic(self: *const ThemeProps, sem: tokens.SemanticToken, level: SurfaceLevel) graphics.Color {
        if (self.semantic_overrides[@backingInt(level)][@backingInt(sem)]) |ovr| {
            return ovr;
        }
        return self.semantic_base[@backingInt(sem)];
    }
};

/// Active `ui-plume` theme resource.
pub const UiTheme = struct {
    props: ThemeProps,
    metrics: Metrics = .{},
    /// Font of all widgets; the default keeps the font of the renderer.
    font: style.Font = .{},
    /// Rules, classes and colours added by the application. It must outlive the theme.
    sheet: ?*const style.StyleSheet = null,

    /// Initializes `UiTheme` with the default dark theme.
    pub fn initDark() UiTheme {
        return .{ .props = createDarkTheme() };
    }

    /// Initializes `UiTheme` with the built-in light theme.
    pub fn initLight() UiTheme {
        return .{ .props = createLightTheme() };
    }

    /// Resolves `token` at `level`.
    pub fn color(self: *const UiTheme, token: tokens.ThemeToken, level: SurfaceLevel) graphics.Color {
        return self.props.resolve(token, level);
    }

    /// Resolves a semantic colour at `level`.
    pub fn semantic(self: *const UiTheme, token: tokens.SemanticToken, level: SurfaceLevel) graphics.Color {
        return self.props.semantic(token, level);
    }

    /// Changes a semantic colour on every surface level, and with it all tokens that use it.
    pub fn setSemantic(self: *UiTheme, token: tokens.SemanticToken, value: graphics.Color) void {
        self.props.semantic_base[@backingInt(token)] = value;
        for (&self.props.semantic_overrides) |*level| level[@backingInt(token)] = null;
    }

    /// Changes a semantic colour on one surface level. `null` returns to the common colour.
    pub fn setSemanticAt(self: *UiTheme, token: tokens.SemanticToken, level: SurfaceLevel, value: ?graphics.Color) void {
        self.props.semantic_overrides[@backingInt(level)][@backingInt(token)] = value;
    }

    /// Gives one widget token its own colour. `null` returns to its semantic colour.
    pub fn setToken(self: *UiTheme, token: tokens.ThemeToken, value: ?graphics.Color) void {
        self.props.token_overrides[@backingInt(token)] = value;
    }

    /// Makes one widget token use another semantic colour.
    pub fn mapToken(self: *UiTheme, token: tokens.ThemeToken, to: tokens.SemanticToken) void {
        self.props.token_map[@backingInt(token)] = to;
    }

    /// Changes the accent colour with its hover, pressed, text, selection and focus variants.
    pub fn setAccent(self: *UiTheme, value: graphics.Color) void {
        const light = self.isLight();
        self.setSemantic(.fill_accent_default, value);
        self.setSemantic(.fill_accent_hover, color_math.lighter(value, 0.08));
        self.setSemantic(.fill_accent_pressed, if (light) color_math.darker(value, 0.10) else color_math.lighter(value, 0.16));
        self.setSemantic(.fill_item_selected, color_math.withAlpha(value, if (light) 0.22 else 0.30));
        self.setSemantic(.text_accent, if (light) value else color_math.lighter(value, 0.20));
        self.setSemantic(.text_selection, color_math.withAlpha(value, 0.45));
        self.setSemantic(.focus_ring, color_math.withAlpha(value, 0.65));
    }

    /// True when text is darker than the window behind it.
    pub fn isLight(self: *const UiTheme) bool {
        const c = self.color(.text_main, .base);
        return c.r + c.g + c.b < 1.5;
    }

    /// Resolves one part of a status tone, adjusted for light or dark themes.
    pub fn toneColor(self: *const UiTheme, tone: StatusTone, part: TonePart, level: SurfaceLevel) graphics.Color {
        const hue: graphics.Color = switch (tone) {
            .neutral => return switch (part) {
                .bg => self.color(.button_bg, level),
                .border => self.color(.field_border, level),
                .fg => self.color(.text_main, level),
            },
            .accent => self.semantic(.status_accent, level),
            .success => self.semantic(.status_success, level),
            .warning => self.semantic(.status_warning, level),
            .danger => self.semantic(.status_danger, level),
        };
        const light = self.isLight();
        return switch (part) {
            .bg => .{ .r = hue.r, .g = hue.g, .b = hue.b, .a = if (light) 0.16 else 0.22 },
            .border => .{ .r = hue.r, .g = hue.g, .b = hue.b, .a = 0.85 },
            // Text moves toward black on light surfaces and toward white on dark ones.
            .fg => if (light)
                .{ .r = hue.r * 0.45, .g = hue.g * 0.45, .b = hue.b * 0.45, .a = 1 }
            else
                .{ .r = 0.3 * hue.r + 0.7, .g = 0.3 * hue.g + 0.7, .b = 0.3 * hue.b + 0.7, .a = 1 },
        };
    }

    /// Hash of everything that widgets take from the theme; changes when the theme changes.
    pub fn fingerprint(self: *const UiTheme) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (self.props.semantic_base) |c| hasher.update(std.mem.asBytes(&c));
        for (self.props.semantic_overrides) |level| {
            for (level) |maybe| {
                const c = maybe orelse graphics.Color{ .r = -1, .g = 0, .b = 0, .a = 0 };
                hasher.update(std.mem.asBytes(&c));
            }
        }
        hasher.update(std.mem.sliceAsBytes(&self.props.token_map));
        for (self.props.token_overrides) |maybe| {
            const c = maybe orelse graphics.Color{ .r = -1, .g = 0, .b = 0, .a = 0 };
            hasher.update(std.mem.asBytes(&c));
        }
        inline for (comptime std.meta.fieldNames(Metrics)) |name| {
            hasher.update(std.mem.asBytes(&@field(self.metrics, name)));
        }
        hasher.update(std.mem.asBytes(&self.font.id));
        const handle: u64 = if (self.font.handle) |h| @bitCast(h) else std.math.maxInt(u64);
        hasher.update(std.mem.asBytes(&handle));
        const sheet: [2]u64 = if (self.sheet) |s| .{ @intFromPtr(s), s.revision } else .{ 0, 0 };
        hasher.update(std.mem.asBytes(&sheet));
        return hasher.final();
    }

    /// Current colour behind a reference from `ref`, `toneRef`, `semanticRef` or `customRef`.
    /// Returns `null` for `0`, which means a fixed colour.
    pub fn resolveRef(self: *const UiTheme, value: u32) ?graphics.Color {
        const a: u8 = @truncate(value >> 8);
        const kind = value >> 24;
        if (kind == ref_custom) {
            const sheet = self.sheet orelse return missing_color;
            return sheet.token(@truncate(value)) orelse missing_color;
        }
        const level = std.enums.fromInt(SurfaceLevel, @as(usize, value & 0xff)) orelse return null;
        return switch (kind) {
            ref_token => self.color(std.enums.fromInt(tokens.ThemeToken, a) orelse return null, level),
            ref_semantic => self.semantic(std.enums.fromInt(tokens.SemanticToken, a) orelse return null, level),
            ref_tone => self.toneColor(
                std.enums.fromInt(StatusTone, a >> 2) orelse return null,
                std.enums.fromInt(TonePart, a & 3) orelse return null,
                level,
            ),
            else => null,
        };
    }

    /// `resolveRef` in the form that `UiTree.recolor` takes.
    pub fn recolorRef(context: *const anyopaque, value: u32) ?graphics.Color {
        const self: *const UiTheme = @ptrCast(@alignCast(context));
        return self.resolveRef(value);
    }
};

const ref_token: u32 = 1;
const ref_tone: u32 = 2;
const ref_semantic: u32 = 3;
const ref_custom: u32 = 4;

/// Visual tone for status widgets such as badges, chips, alerts and toasts.
pub const StatusTone = enum(u8) {
    neutral,
    accent,
    success,
    warning,
    danger,
};

/// One paintable part of a status tone.
pub const TonePart = enum(u8) { bg, border, fg };

/// Reference stored in `UiStyle.*_ref` so a theme change can repaint the node.
pub fn ref(token: tokens.ThemeToken, level: SurfaceLevel) u32 {
    return (ref_token << 24) | (@as(u32, @intCast(@backingInt(token))) << 8) | @as(u32, @intCast(@backingInt(level)));
}

/// Like `ref`, for a status tone.
pub fn toneRef(tone: StatusTone, part: TonePart, level: SurfaceLevel) u32 {
    const a = (@as(u32, @intCast(@backingInt(tone))) << 2) | @backingInt(part);
    return (ref_tone << 24) | (a << 8) | @as(u32, @intCast(@backingInt(level)));
}

/// Like `ref`, for a semantic colour.
pub fn semanticRef(token: tokens.SemanticToken, level: SurfaceLevel) u32 {
    return (ref_semantic << 24) | (@as(u32, @intCast(@backingInt(token))) << 8) | @as(u32, @intCast(@backingInt(level)));
}

/// Like `ref`, for a token of the style sheet.
pub fn customRef(hash: style.NameHash) u32 {
    return (ref_custom << 24) | @as(u32, hash);
}

/// Surface level stored in a theme reference, or `null` when it has none.
pub fn refLevel(value: u32) ?SurfaceLevel {
    if (value == 0 or value >> 24 == ref_custom) return null;
    return std.enums.fromInt(SurfaceLevel, @as(usize, value & 0xff));
}

/// Surface level for a widget that did not ask for one: one step above the nearest
/// container surface, or `.higher` outside any container.
pub fn inheritedLevel(tree: *const ui_core.UiTree, parent: ?usize) SurfaceLevel {
    var cur = parent;
    var guard: usize = 0;
    while (cur) |i| : (guard += 1) {
        if (i >= tree.nodes.items.len or guard > tree.nodes.items.len) break;
        const surface = tree.nodes.items[i].surface;
        if (surface != 0) {
            const base = std.enums.fromInt(SurfaceLevel, @as(usize, surface) - 1) orelse break;
            return switch (base) {
                .base => .higher,
                .higher => .highest,
                .highest => .highest,
                .floating => .floating,
            };
        }
        cur = tree.logicalParent(i);
    }
    return .higher;
}

fn defaultTokenMap() [TOKEN_COUNT]tokens.SemanticToken {
    var map: [TOKEN_COUNT]tokens.SemanticToken = undefined;
    for (std.enums.values(tokens.ThemeToken)) |token| map[@backingInt(token)] = defaultSemantic(token);
    return map;
}

fn defaultSemantic(token: tokens.ThemeToken) tokens.SemanticToken {
    return switch (token) {
        .window_bg => .surface_window,
        .focus_ring => .focus_ring,
        .text_main => .text_default,
        .text_dim => .text_dim,
        .text_accent => .text_accent,
        .button_bg => .fill_solid_default,
        .button_bg_hover => .fill_solid_hover,
        .button_bg_pressed => .fill_solid_pressed,
        .button_bg_disabled => .fill_solid_disabled,
        .button_text => .text_default,
        .button_text_disabled => .text_disabled,
        .button_primary_bg => .fill_accent_default,
        .button_primary_bg_hover => .fill_accent_hover,
        .button_primary_bg_pressed => .fill_accent_pressed,
        .button_primary_bg_disabled => .fill_accent_disabled,
        .button_primary_text => .text_on_accent,
        .button_primary_text_disabled => .text_disabled,
        .button_plain_bg => .fill_none,
        .button_plain_bg_hover => .fill_item_hover,
        .button_plain_bg_pressed => .fill_item_pressed,
        .slider_bg => .fill_solid_default,
        .slider_bg_hover => .fill_solid_hover,
        .slider_bg_pressed => .fill_solid_pressed,
        .slider_bg_disabled => .fill_solid_disabled,
        .slider_bar => .fill_accent_default,
        .slider_bar_hover => .fill_accent_hover,
        .slider_bar_pressed => .fill_accent_pressed,
        .slider_bar_disabled => .fill_accent_disabled,
        .slider_text => .text_on_accent,
        .slider_text_disabled => .text_disabled,
        .checkbox_bg => .fill_field_default,
        .checkbox_bg_checked => .fill_accent_default,
        .checkbox_bg_disabled => .fill_solid_disabled,
        .checkbox_border => .border_default,
        .checkbox_mark => .text_on_accent,
        .checkbox_text => .text_default,
        .radio_bg => .fill_field_default,
        .radio_border => .border_default,
        .radio_mark => .fill_accent_default,
        .switch_bg => .fill_field_default,
        .switch_bg_checked => .fill_accent_default,
        .switch_border => .border_default,
        .switch_slide => .text_on_accent,
        .field_bg => .fill_field_default,
        .field_bg_hover => .fill_field_hover,
        .field_border => .border_default,
        .field_text => .text_default,
        .pane_header_bg => .surface_pane_header,
        .pane_header_border => .border_default,
        .pane_header_divider => .border_default,
        .pane_header_text => .text_default,
        .pane_body_bg => .surface_pane_body,
        .subpane_header_bg => .surface_subpane_header,
        .subpane_header_border => .border_default,
        .subpane_header_text => .text_default,
        .subpane_body_bg => .surface_subpane_body,
        .subpane_body_border => .border_default,
        .group_bg => .surface_group,
        .group_border => .border_default,
        .group_header_text => .text_default,
        .menu_bg => .surface_menu,
        .menu_border => .border_default,
        .item_hover => .fill_item_hover,
        .item_selected => .fill_item_selected,
        .scrollbar_bg => .fill_none,
        .scrollbar_thumb => .fill_solid_default,
        .scrollbar_thumb_hover => .fill_solid_hover,
        .tab_strip_bg => .surface_pane_header,
        .axis_x => .axis_x,
        .axis_y => .axis_y,
        .axis_z => .axis_z,
        .axis_w => .axis_w,
        .button_border => .fill_none,
        .button_danger_bg => .fill_danger_default,
        .button_danger_bg_hover => .fill_danger_hover,
        .button_danger_bg_pressed => .fill_danger_pressed,
        .button_danger_text => .text_on_accent,
        .slider_text_hover => .text_on_accent,
        .checkbox_bg_hover => .fill_field_pressed,
        .checkbox_bg_checked_hover => .fill_accent_hover,
        .checkbox_border_hover => .border_hover,
        .checkbox_text_disabled => .text_disabled,
        .radio_border_hover => .border_hover,
        .radio_mark_hover => .fill_accent_hover,
        .switch_bg_hover => .fill_field_pressed,
        .switch_bg_checked_hover => .fill_accent_hover,
        .switch_bg_disabled => .fill_solid_disabled,
        .switch_border_hover => .border_hover,
        .switch_slide_disabled => .text_disabled,
        .field_border_hover => .border_hover,
        .field_border_focus => .focus_ring,
        .field_text_disabled => .text_disabled,
        .field_cursor => .text_cursor,
        .field_selection => .text_selection,
        .range_handle_bg => .fill_handle,
        .range_handle_border => .focus_ring,
        .item_border_hover => .border_default,
        .item_text => .text_default,
        .item_text_disabled => .text_disabled,
        .tree_icon => .text_accent,
        .tree_icon_leaf => .text_dim,
        .tree_hidden => .text_hidden,
        .scrollbar_thumb_pressed => .fill_solid_pressed,
        .tab_bg => .fill_solid_default,
        .tab_bg_hover => .fill_solid_hover,
        .tab_bg_pressed => .fill_solid_pressed,
        .tab_text => .text_default,
        .tab_text_disabled => .text_disabled,
        .tab_active_bg => .fill_accent_default,
        .tab_active_bg_hover => .fill_accent_hover,
        .tab_active_bg_pressed => .fill_accent_pressed,
        .tab_active_text => .text_on_accent,
        .split_divider => .border_default,
        .split_divider_hover => .fill_accent_hover,
        .separator => .border_default,
        .dialog_bg => .surface_pane_body,
        .dialog_header_bg => .surface_pane_header,
        .dialog_border => .border_default,
        .scrim => .scrim,
        .tooltip_bg => .surface_menu,
        .tooltip_border => .border_default,
        .tooltip_text => .text_default,
        .table_row_striped => .surface_subpane_body,
        .color_handle_border => .text_on_accent,
        .swatch_empty => .fill_empty,
        .plot_line => .plot_line,
        .drag_ghost_bg => .surface_drag_ghost,
        .drag_ghost_text => .text_on_accent,
    };
}

fn baseColors(comptime pick: fn (tokens.SemanticToken) graphics.Color) [SEMANTIC_COUNT]graphics.Color {
    var base: [SEMANTIC_COUNT]graphics.Color = undefined;
    for (std.enums.values(tokens.SemanticToken)) |token| base[@backingInt(token)] = pick(token);
    return base;
}

fn darkColor(token: tokens.SemanticToken) graphics.Color {
    return switch (token) {
        .surface_window => palette.GRAY_0,
        .surface_pane_header => palette.GRAY_0,
        .surface_pane_body => palette.GRAY_1,
        .surface_subpane_header => palette.GRAY_2,
        .surface_subpane_body => palette.GRAY_1,
        .surface_group => palette.GRAY_2,
        .surface_dialog => palette.GRAY_1,
        .surface_menu => palette.GRAY_1,
        .border_default => palette.WARM_GRAY_1,
        .text_default => palette.LIGHT_GRAY_1,
        .text_dim => palette.LIGHT_GRAY_2,
        .text_accent => color_math.lighter(palette.ACCENT, 0.20),
        .text_disabled => color_math.withAlpha(palette.LIGHT_GRAY_1, 0.40),
        .text_on_accent => palette.WHITE,
        .fill_accent_default => palette.ACCENT,
        .fill_accent_hover => color_math.lighter(palette.ACCENT, 0.08),
        .fill_accent_pressed => color_math.lighter(palette.ACCENT, 0.16),
        .fill_accent_disabled => color_math.withAlpha(palette.GRAY_3, 0.70),
        .fill_solid_default => palette.GRAY_3,
        .fill_solid_hover => color_math.lighter(palette.GRAY_3, 0.08),
        .fill_solid_pressed => color_math.lighter(palette.GRAY_3, 0.16),
        .fill_solid_disabled => color_math.withAlpha(palette.GRAY_2, 0.70),
        .fill_item_default => palette.TRANSPARENT,
        .fill_item_hover => color_math.lighter(palette.GRAY_1, 0.06),
        .fill_item_pressed => color_math.lighter(palette.GRAY_1, 0.12),
        .fill_item_selected => color_math.withAlpha(palette.ACCENT, 0.30),
        .fill_field_default => palette.GRAY_2,
        .fill_field_hover => color_math.lighter(palette.GRAY_2, 0.06),
        .fill_field_pressed => color_math.lighter(palette.GRAY_2, 0.12),
        .fill_none => palette.TRANSPARENT,
        .axis_x => palette.X_AXIS,
        .axis_y => palette.Y_AXIS,
        .axis_z => palette.Z_AXIS,
        .axis_w => palette.W_AXIS,
        .focus_ring => color_math.withAlpha(palette.ACCENT, 0.65),
        .border_hover => color_math.lighter(palette.WARM_GRAY_1, 0.25),
        .text_cursor => palette.LIGHT_GRAY_1,
        .text_selection => .{ .r = 0.18, .g = 0.45, .b = 0.85, .a = 0.45 },
        .text_hidden => .{ .r = 0.44, .g = 0.45, .b = 0.49, .a = 0.65 },
        .fill_danger_default => .{ .r = 0.72, .g = 0.18, .b = 0.20, .a = 1 },
        .fill_danger_hover => color_math.lighter(.{ .r = 0.72, .g = 0.18, .b = 0.20, .a = 1 }, 0.08),
        .fill_danger_pressed => color_math.lighter(.{ .r = 0.72, .g = 0.18, .b = 0.20, .a = 1 }, 0.16),
        .fill_handle => .{ .r = 0.92, .g = 0.93, .b = 0.95, .a = 1 },
        .fill_empty => .{ .r = 0.16, .g = 0.17, .b = 0.19, .a = 1 },
        .scrim => .{ .r = 0, .g = 0, .b = 0, .a = 0.5 },
        .plot_line => .{ .r = 0.35, .g = 0.65, .b = 0.98, .a = 1 },
        .surface_drag_ghost => .{ .r = 0.1, .g = 0.1, .b = 0.12, .a = 0.9 },
        .status_accent => .{ .r = 0.25, .g = 0.55, .b = 0.92, .a = 1 },
        .status_success => .{ .r = 0.22, .g = 0.72, .b = 0.44, .a = 1 },
        .status_warning => .{ .r = 0.88, .g = 0.62, .b = 0.18, .a = 1 },
        .status_danger => .{ .r = 0.88, .g = 0.30, .b = 0.32, .a = 1 },
    };
}

fn lightColor(token: tokens.SemanticToken) graphics.Color {
    return switch (token) {
        .surface_window => .{ .r = 0.91, .g = 0.92, .b = 0.94, .a = 1 },
        .surface_pane_header => .{ .r = 0.87, .g = 0.88, .b = 0.91, .a = 1 },
        .surface_pane_body => .{ .r = 0.94, .g = 0.95, .b = 0.96, .a = 1 },
        .surface_subpane_header => .{ .r = 0.85, .g = 0.86, .b = 0.89, .a = 1 },
        .surface_subpane_body => .{ .r = 0.92, .g = 0.93, .b = 0.95, .a = 1 },
        .surface_group => .{ .r = 0.89, .g = 0.90, .b = 0.93, .a = 1 },
        .surface_dialog => .{ .r = 0.96, .g = 0.96, .b = 0.98, .a = 1 },
        .surface_menu => .{ .r = 0.97, .g = 0.97, .b = 0.98, .a = 1 },
        .border_default => .{ .r = 0.72, .g = 0.74, .b = 0.78, .a = 1 },
        .text_default => .{ .r = 0.12, .g = 0.13, .b = 0.16, .a = 1 },
        .text_dim => .{ .r = 0.42, .g = 0.44, .b = 0.48, .a = 1 },
        .text_accent => palette.ACCENT,
        .text_disabled => .{ .r = 0.55, .g = 0.57, .b = 0.60, .a = 0.7 },
        .text_on_accent => palette.WHITE,
        .fill_accent_default => palette.ACCENT,
        .fill_accent_hover => color_math.lighter(palette.ACCENT, 0.08),
        .fill_accent_pressed => color_math.darker(palette.ACCENT, 0.10),
        .fill_accent_disabled => .{ .r = 0.75, .g = 0.77, .b = 0.80, .a = 0.7 },
        .fill_solid_default => .{ .r = 0.82, .g = 0.84, .b = 0.87, .a = 1 },
        .fill_solid_hover => .{ .r = 0.77, .g = 0.79, .b = 0.83, .a = 1 },
        .fill_solid_pressed => .{ .r = 0.72, .g = 0.74, .b = 0.78, .a = 1 },
        .fill_solid_disabled => .{ .r = 0.86, .g = 0.87, .b = 0.89, .a = 0.7 },
        .fill_item_default => palette.TRANSPARENT,
        .fill_item_hover => .{ .r = 0.84, .g = 0.86, .b = 0.90, .a = 1 },
        .fill_item_pressed => .{ .r = 0.78, .g = 0.81, .b = 0.86, .a = 1 },
        .fill_item_selected => color_math.withAlpha(palette.ACCENT, 0.22),
        .fill_field_default => .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1 },
        .fill_field_hover => .{ .r = 0.98, .g = 0.98, .b = 0.99, .a = 1 },
        .fill_field_pressed => .{ .r = 0.95, .g = 0.96, .b = 0.98, .a = 1 },
        .fill_none => palette.TRANSPARENT,
        .axis_x => palette.X_AXIS,
        .axis_y => palette.Y_AXIS,
        .axis_z => palette.Z_AXIS,
        .axis_w => palette.W_AXIS,
        .focus_ring => color_math.withAlpha(palette.ACCENT, 0.65),
        .border_hover => .{ .r = 0.54, .g = 0.57, .b = 0.62, .a = 1 },
        .text_cursor => .{ .r = 0.12, .g = 0.13, .b = 0.16, .a = 1 },
        .text_selection => .{ .r = 0.18, .g = 0.45, .b = 0.85, .a = 0.30 },
        .text_hidden => .{ .r = 0.52, .g = 0.54, .b = 0.58, .a = 0.75 },
        .fill_danger_default => .{ .r = 0.76, .g = 0.20, .b = 0.22, .a = 1 },
        .fill_danger_hover => color_math.lighter(.{ .r = 0.76, .g = 0.20, .b = 0.22, .a = 1 }, 0.08),
        .fill_danger_pressed => color_math.darker(.{ .r = 0.76, .g = 0.20, .b = 0.22, .a = 1 }, 0.10),
        .fill_handle => .{ .r = 1, .g = 1, .b = 1, .a = 1 },
        .fill_empty => .{ .r = 0.84, .g = 0.85, .b = 0.88, .a = 1 },
        .scrim => .{ .r = 0, .g = 0, .b = 0, .a = 0.35 },
        .plot_line => .{ .r = 0.10, .g = 0.42, .b = 0.80, .a = 1 },
        .surface_drag_ghost => .{ .r = 0.1, .g = 0.1, .b = 0.12, .a = 0.9 },
        .status_accent => .{ .r = 0.25, .g = 0.55, .b = 0.92, .a = 1 },
        .status_success => .{ .r = 0.22, .g = 0.72, .b = 0.44, .a = 1 },
        .status_warning => .{ .r = 0.88, .g = 0.62, .b = 0.18, .a = 1 },
        .status_danger => .{ .r = 0.88, .g = 0.30, .b = 0.32, .a = 1 },
    };
}

/// Builds the default `ui-plume` dark theme.
pub fn createDarkTheme() ThemeProps {
    var overrides: [LEVEL_COUNT][SEMANTIC_COUNT]?graphics.Color = @splat(@splat(null));
    // Group / subpane header context (`highest`) lightens controls and fields for contrast.
    overrides[@backingInt(SurfaceLevel.highest)][@backingInt(tokens.SemanticToken.fill_solid_default)] = color_math.lighter(palette.GRAY_3, 0.06);
    overrides[@backingInt(SurfaceLevel.highest)][@backingInt(tokens.SemanticToken.fill_solid_hover)] = color_math.lighter(palette.GRAY_3, 0.12);
    overrides[@backingInt(SurfaceLevel.highest)][@backingInt(tokens.SemanticToken.fill_field_default)] = palette.GRAY_1;
    overrides[@backingInt(SurfaceLevel.highest)][@backingInt(tokens.SemanticToken.fill_field_hover)] = color_math.lighter(palette.GRAY_1, 0.05);
    // Floating context (`floating`) gives crisp contrast for menus/popovers.
    overrides[@backingInt(SurfaceLevel.floating)][@backingInt(tokens.SemanticToken.fill_solid_default)] = palette.GRAY_3;
    overrides[@backingInt(SurfaceLevel.floating)][@backingInt(tokens.SemanticToken.fill_field_default)] = palette.GRAY_2;
    overrides[@backingInt(SurfaceLevel.floating)][@backingInt(tokens.SemanticToken.fill_item_hover)] = color_math.lighter(palette.GRAY_2, 0.06);

    return .{
        .semantic_base = baseColors(darkColor),
        .semantic_overrides = overrides,
        .token_map = defaultTokenMap(),
    };
}

/// Builds a clean light theme variant for `ui-plume`.
pub fn createLightTheme() ThemeProps {
    const overrides: [LEVEL_COUNT][SEMANTIC_COUNT]?graphics.Color = @splat(@splat(null));
    return .{
        .semantic_base = baseColors(lightColor),
        .semantic_overrides = overrides,
        .token_map = defaultTokenMap(),
    };
}
