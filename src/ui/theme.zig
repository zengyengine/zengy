//! Semantic design tokens and runtime theme presets (`UiTheme`).

const graphics = @import("graphics");
const ui_core = @import("ui_core.zig");

/// Interaction and selection state flags used by `UiTheme.resolveStyle`.
pub const StyleStateFlags = struct {
    /// Pointer is hovering over the node.
    hovered: bool = false,
    /// Node is actively pressed.
    pressed: bool = false,
    /// Node currently holds keyboard/gamepad focus.
    focused: bool = false,
    /// Node is disabled and non-interactive.
    disabled: bool = false,
    /// Node is in a selected/active state.
    selected: bool = false,
};

/// Semantic design token set for runtime theming (Dark, Light, High-Contrast, or custom).
pub const UiTheme = struct {
    bg_canvas: graphics.Color,
    bg_surface: graphics.Color,
    bg_inset: graphics.Color,
    border: graphics.Color,
    accent: graphics.Color,
    accent_hover: graphics.Color,
    danger: graphics.Color,
    text_primary: graphics.Color,
    text_muted: graphics.Color,
    radius_sm: f32 = 6.0,
    radius_md: f32 = 10.0,
    radius_lg: f32 = 14.0,
    space_sm: f32 = 8.0,
    space_md: f32 = 14.0,

    /// Default dark-slate theme preset.
    pub fn dark() UiTheme {
        return .{
            .bg_canvas = .{ .r = 0.04, .g = 0.055, .b = 0.085, .a = 1.0 },
            .bg_surface = .{ .r = 0.08, .g = 0.105, .b = 0.15, .a = 1.0 },
            .bg_inset = .{ .r = 0.05, .g = 0.068, .b = 0.10, .a = 1.0 },
            .border = .{ .r = 0.18, .g = 0.23, .b = 0.31, .a = 0.90 },
            .accent = .{ .r = 0.18, .g = 0.72, .b = 0.48, .a = 1.0 },
            .accent_hover = .{ .r = 0.28, .g = 0.85, .b = 0.58, .a = 1.0 },
            .danger = .{ .r = 0.86, .g = 0.26, .b = 0.26, .a = 1.0 },
            .text_primary = .{ .r = 0.93, .g = 0.95, .b = 0.99, .a = 1.0 },
            .text_muted = .{ .r = 0.64, .g = 0.71, .b = 0.82, .a = 1.0 },
        };
    }

    /// Clean light theme preset.
    pub fn light() UiTheme {
        return .{
            .bg_canvas = .{ .r = 0.93, .g = 0.95, .b = 0.98, .a = 1.0 },
            .bg_surface = .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 },
            .bg_inset = .{ .r = 0.90, .g = 0.92, .b = 0.96, .a = 1.0 },
            .border = .{ .r = 0.76, .g = 0.80, .b = 0.87, .a = 1.0 },
            .accent = .{ .r = 0.12, .g = 0.52, .b = 0.38, .a = 1.0 },
            .accent_hover = .{ .r = 0.16, .g = 0.64, .b = 0.47, .a = 1.0 },
            .danger = .{ .r = 0.78, .g = 0.18, .b = 0.18, .a = 1.0 },
            .text_primary = .{ .r = 0.10, .g = 0.13, .b = 0.18, .a = 1.0 },
            .text_muted = .{ .r = 0.38, .g = 0.44, .b = 0.54, .a = 1.0 },
        };
    }

    /// High-contrast accessibility theme preset.
    pub fn highContrast() UiTheme {
        return .{
            .bg_canvas = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 1.0 },
            .bg_surface = .{ .r = 0.05, .g = 0.05, .b = 0.05, .a = 1.0 },
            .bg_inset = .{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 1.0 },
            .border = .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 },
            .accent = .{ .r = 1.0, .g = 0.85, .b = 0.0, .a = 1.0 },
            .accent_hover = .{ .r = 1.0, .g = 0.95, .b = 0.4, .a = 1.0 },
            .danger = .{ .r = 1.0, .g = 0.25, .b = 0.25, .a = 1.0 },
            .text_primary = .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 },
            .text_muted = .{ .r = 0.85, .g = 0.85, .b = 0.85, .a = 1.0 },
        };
    }

    /// Applies surface panel tokens to `style`.
    pub fn applyPanelStyle(self: UiTheme, style: *ui_core.UiStyle) void {
        style.bg_color = self.bg_surface;
        style.border_color = self.border;
        style.border_widths = .{ 1, 1, 1, 1 };
        style.corner_radii = .{ self.radius_md, self.radius_md, self.radius_md, self.radius_md };
        style.padding = self.space_md;
    }

    /// Applies interactive accent button tokens to `style`.
    pub fn applyButtonStyle(self: UiTheme, style: *ui_core.UiStyle) void {
        style.bg_color = self.accent;
        style.hover_bg_color = self.accent_hover;
        style.border_color = self.border;
        style.border_widths = .{ 1, 1, 1, 1 };
        style.corner_radii = .{ self.radius_sm, self.radius_sm, self.radius_sm, self.radius_sm };
        style.text_color = self.text_primary;
    }

    /// Resolves effective `UiStyle` for `base` given interaction `flags` and `theme` tokens.
    pub fn resolveStyle(theme: UiTheme, base: ui_core.UiStyle, flags: StyleStateFlags) ui_core.UiStyle {
        var resolved = base;
        if (flags.disabled) {
            resolved.bg_color = base.disabled_bg_color orelse theme.bg_inset;
            resolved.text_color = base.disabled_text_color orelse theme.text_muted;
            resolved.border_color = base.disabled_border_color orelse theme.border;
            resolved.opacity *= 0.6;
            return resolved;
        }
        if (flags.pressed) {
            resolved.bg_color = base.pressed_bg_color orelse theme.accent;
            resolved.border_color = base.pressed_border_color orelse theme.accent_hover;
        } else if (flags.hovered) {
            resolved.bg_color = base.hover_bg_color orelse theme.accent_hover;
            resolved.border_color = base.hover_border_color orelse theme.accent;
        } else if (flags.selected) {
            resolved.bg_color = theme.accent;
            resolved.border_color = theme.accent_hover;
        }
        if (flags.focused) {
            resolved.border_color = base.focus_ring_color;
            if (resolved.border_widths[0] == 0 and resolved.border_widths[1] == 0 and
                resolved.border_widths[2] == 0 and resolved.border_widths[3] == 0)
            {
                resolved.border_widths = .{ 1, 1, 1, 1 };
            }
        }
        return resolved;
    }
};
