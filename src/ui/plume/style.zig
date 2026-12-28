//! Style overrides for `ui-plume` widgets.
//!
//! The look of a node comes from four layers, each one stronger than the one before it:
//!
//! 1. the built-in look, made of theme tokens and `theme.Metrics`;
//! 2. the `StyleSheet` of the theme: rules for a `Part`, then rules for the class of the widget;
//! 3. the `PartStyle` of the widget itself, from its `style` property or `skin.setStyle`;
//! 4. fields that the application writes to `UiNode.style`.
//!
//! A `PartStyle` has a `normal` patch and one patch per interaction state. `normal` keeps the
//! state colours of the built-in look for checked, disabled and focused widgets; set the patch of
//! that state to replace them too.

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const tokens = @import("tokens.zig");

/// A paintable or sizeable piece of a widget. Style sheets address widgets by part.
pub const Part = enum(u8) {
    /// A node without its own rules, such as a layout row.
    none,
    label,
    icon,
    button,
    button_primary,
    button_plain,
    button_tool,
    button_danger,
    text_input,
    textarea,
    slider_track,
    slider_fill,
    slider_label,
    number_frame,
    number_sigil,
    number_label,
    number_value,
    number_stepper,
    range_track,
    range_fill,
    range_handle,
    combobox,
    combobox_popup,
    combobox_option,
    keybind,
    checkbox,
    checkbox_box,
    checkbox_mark,
    checkbox_label,
    radio,
    radio_box,
    radio_mark,
    radio_label,
    switch_track,
    switch_knob,
    disclosure,
    disclosure_icon,
    disclosure_label,
    accordion,
    accordion_body,
    toggle_group,
    toggle_item,
    menu_popup,
    menu_item,
    menu_mark,
    menu_shortcut,
    menu_separator,
    menubar,
    list,
    list_row,
    tree,
    tree_row,
    tree_chevron,
    tree_icon,
    tree_label,
    tab_strip,
    tab,
    tab_panel,
    tab_badge,
    split_divider,
    scroll_track,
    scroll_thumb,
    dialog_scrim,
    dialog,
    dialog_header,
    dialog_title,
    dialog_body,
    dialog_footer,
    tooltip,
    tooltip_text,
    sheet,
    toast,
    toast_text,
    pane,
    pane_header,
    pane_title,
    pane_body,
    subpane,
    subpane_header,
    subpane_title,
    subpane_body,
    group,
    group_header,
    group_title,
    group_body,
    card,
    card_header,
    card_title,
    card_subtitle,
    card_body,
    card_footer,
    badge,
    badge_text,
    chip,
    chip_text,
    alert,
    alert_icon,
    alert_title,
    alert_text,
    separator,
    progress_track,
    progress_fill,
    spinner_track,
    spinner_dot,
    table,
    table_header,
    table_header_cell,
    table_row,
    table_cell,
    breadcrumb,
    breadcrumb_item,
    palette_panel,
    palette_row,
    palette_text,
    property_label,
    console,
    asset_grid,
    asset_tile,
    asset_label,
    canvas_area,
    drag_ghost,
    color_swatch,
    color_track,
    color_thumb,
    color_popup,
    color_label,
    dock,
    dock_panel,
    keyboard,

    /// Whether a custom background is shaded while the pointer is over the part.
    pub fn reactsToPointer(part: Part) bool {
        return switch (part) {
            .button, .button_primary, .button_plain, .button_tool, .button_danger => true,
            .text_input, .textarea, .number_frame, .slider_track, .slider_fill => true,
            .combobox, .combobox_option, .keybind, .checkbox_box, .radio_box, .switch_track => true,
            .toggle_item, .menu_item, .list_row, .tree_row, .tab, .asset_tile => true,
            .table_header_cell, .table_row, .breadcrumb_item, .palette_row => true,
            else => false,
        };
    }
};

/// Hash of a user-defined token or class name, as stored in theme references.
pub const NameHash = u24;

/// Hashes the name of a user-defined token or style class.
pub fn nameHash(name: []const u8) NameHash {
    const wide = std.hash.Wyhash.hash(0x9e37, name);
    const short: NameHash = @truncate(wide);
    return if (short == 0) 1 else short;
}

/// A colour in a patch: fixed, or looked up in the theme so that it follows theme changes.
pub const Paint = union(enum) {
    color: graphics.Color,
    /// The colour of a widget token, such as `.button_primary_bg`.
    token: tokens.ThemeToken,
    /// A semantic colour, such as `.fill_accent_default`.
    semantic: tokens.SemanticToken,
    /// A token defined with `StyleSheet.defineToken`. See `named`.
    custom: NameHash,

    /// A user-defined token. An unknown name is painted in magenta.
    pub fn named(name: []const u8) Paint {
        return .{ .custom = nameHash(name) };
    }

    /// An opaque colour from components in `[0, 1]`.
    pub fn rgb(r: f32, g: f32, b: f32) Paint {
        return .{ .color = .{ .r = r, .g = g, .b = b, .a = 1 } };
    }

    /// A colour from `#RGB`, `#RRGGBB` or `#RRGGBBAA` known at compile time.
    pub fn hex(comptime text: []const u8) Paint {
        return .{ .color = comptime parseHex(text) catch @compileError("not a colour: " ++ text) };
    }
};

/// Parses `#RGB`, `#RRGGBB` or `#RRGGBBAA`.
pub fn parseHex(text: []const u8) error{InvalidColor}!graphics.Color {
    if (text.len == 0 or text[0] != '#') return error.InvalidColor;
    const digits = text[1..];
    var bytes: [4]u8 = .{ 0, 0, 0, 255 };
    switch (digits.len) {
        3 => for (digits, 0..) |c, i| {
            bytes[i] = 17 * (std.fmt.charToDigit(c, 16) catch return error.InvalidColor);
        },
        6, 8 => for (0..digits.len / 2) |i| {
            const high = std.fmt.charToDigit(digits[i * 2], 16) catch return error.InvalidColor;
            const low = std.fmt.charToDigit(digits[i * 2 + 1], 16) catch return error.InvalidColor;
            bytes[i] = high * 16 + low;
        },
        else => return error.InvalidColor,
    }
    return .{
        .r = @as(f32, @floatFromInt(bytes[0])) / 255.0,
        .g = @as(f32, @floatFromInt(bytes[1])) / 255.0,
        .b = @as(f32, @floatFromInt(bytes[2])) / 255.0,
        .a = @as(f32, @floatFromInt(bytes[3])) / 255.0,
    };
}

/// Font of a part. Give the registry handle, or the backend font id.
pub const Font = struct {
    id: u64 = 0,
    handle: ?ui_core.fonts.FontHandle = null,
};

/// Changes to the look of one part. Fields that stay `null` keep the value of the layer below.
pub const Patch = struct {
    bg: ?Paint = null,
    text: ?Paint = null,
    border: ?Paint = null,
    /// Vector icon of the part. An icon that has the colour of the text follows `text`.
    icon: ?Paint = null,
    /// Text caret of an input.
    caret: ?Paint = null,
    /// Selected text of an input.
    selection: ?Paint = null,
    /// Width of all four borders.
    border_width: ?f32 = null,
    /// Border widths as top, right, bottom, left. Stronger than `border_width`.
    border_widths: ?[4]f32 = null,
    /// Radius of the corners that the part rounds.
    radius: ?f32 = null,
    /// Radii as top left, top right, bottom right, bottom left. Stronger than `radius`.
    corner_radii: ?[4]f32 = null,
    padding: ?ui_core.Edges = null,
    gap: ?f32 = null,
    width: ?ui_core.SizeSpec = null,
    height: ?f32 = null,
    min_width: ?f32 = null,
    min_height: ?f32 = null,
    /// Text size in logical pixels.
    font_size: ?f32 = null,
    font: ?Font = null,
    icon_size: ?f32 = null,
    opacity: ?f32 = null,
    shadow: ?ui_core.ShadowSpec = null,

    /// True when the patch changes nothing.
    pub fn isEmpty(self: *const Patch) bool {
        inline for (comptime std.meta.fieldNames(Patch)) |name| {
            if (@field(self, name) != null) return false;
        }
        return true;
    }
};

/// Look of one part in every interaction state. Later states win: checked, hover, pressed, focus,
/// disabled.
pub const PartStyle = struct {
    normal: Patch = .{},
    /// Checked, selected or active.
    checked: Patch = .{},
    hover: Patch = .{},
    pressed: Patch = .{},
    /// Keyboard focus, or editing for number inputs.
    focus: Patch = .{},
    disabled: Patch = .{},

    /// True when no state changes anything.
    pub fn isEmpty(self: *const PartStyle) bool {
        inline for (comptime std.meta.fieldNames(PartStyle)) |name| {
            if (!@field(self, name).isEmpty()) return false;
        }
        return true;
    }
};

/// Rules, classes and colours that an application adds to a theme. Assign it to `UiTheme.sheet`;
/// it must outlive the theme. Changes repaint the widgets on the next frame.
pub const StyleSheet = struct {
    allocator: std.mem.Allocator,
    rules: std.AutoArrayHashMapUnmanaged(Key, *PartStyle) = .empty,
    names: std.AutoArrayHashMapUnmanaged(NameHash, []const u8) = .empty,
    custom: std.AutoArrayHashMapUnmanaged(NameHash, graphics.Color) = .empty,
    /// Increased by every change.
    revision: u64 = 0,

    /// Identifies a rule: a part, within a class or for every widget (`0`).
    pub const Key = struct { class: NameHash, part: Part };

    pub fn init(allocator: std.mem.Allocator) StyleSheet {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *StyleSheet) void {
        for (self.rules.values()) |entry| self.allocator.destroy(entry);
        self.rules.deinit(self.allocator);
        for (self.names.values()) |name| self.allocator.free(name);
        self.names.deinit(self.allocator);
        self.custom.deinit(self.allocator);
        self.* = undefined;
    }

    /// Styles `part` of every widget. Replaces an earlier rule for it.
    pub fn set(self: *StyleSheet, part: Part, value: PartStyle) !void {
        return self.put(.{ .class = 0, .part = part }, value);
    }

    /// Styles `part` of the widgets that have `class`.
    pub fn setClass(self: *StyleSheet, class: []const u8, part: Part, value: PartStyle) !void {
        return self.put(.{ .class = try self.intern(class), .part = part }, value);
    }

    fn put(self: *StyleSheet, key: Key, value: PartStyle) !void {
        if (self.rules.get(key)) |entry| {
            entry.* = value;
        } else {
            try self.rules.ensureUnusedCapacity(self.allocator, 1);
            const entry = try self.allocator.create(PartStyle);
            entry.* = value;
            self.rules.putAssumeCapacity(key, entry);
        }
        self.revision += 1;
    }

    /// Removes the rule for `part`, of `class` or of every widget (`null`).
    pub fn remove(self: *StyleSheet, class: ?[]const u8, part: Part) void {
        const key: Key = .{ .class = if (class) |name| nameHash(name) else 0, .part = part };
        const removed = self.rules.fetchOrderedRemove(key) orelse return;
        self.allocator.destroy(removed.value);
        self.revision += 1;
    }

    /// Defines or changes a colour that patches name with `Paint.named`.
    pub fn defineToken(self: *StyleSheet, name: []const u8, value: graphics.Color) !void {
        const hash = try self.intern(name);
        try self.custom.put(self.allocator, hash, value);
        self.revision += 1;
    }

    /// Colour of a user-defined token, or `null` when it has none.
    pub fn token(self: *const StyleSheet, hash: NameHash) ?graphics.Color {
        return self.custom.get(hash);
    }

    /// Rule for `part` within `class`, or for every widget when `class` is `0`.
    pub fn rule(self: *const StyleSheet, class: NameHash, part: Part) ?*const PartStyle {
        return self.rules.get(.{ .class = class, .part = part });
    }

    /// Name behind a hash that this sheet has seen.
    pub fn nameOf(self: *const StyleSheet, hash: NameHash) ?[]const u8 {
        return self.names.get(hash);
    }

    /// Exchanges the rules, names and colours of two sheets. Both count as changed.
    pub fn swapContents(self: *StyleSheet, other: *StyleSheet) void {
        const revision = @max(self.revision, other.revision) + 1;
        std.mem.swap(StyleSheet, self, other);
        self.revision = revision;
        other.revision = revision;
    }

    fn intern(self: *StyleSheet, name: []const u8) !NameHash {
        if (name.len == 0) return error.EmptyName;
        const hash = nameHash(name);
        if (self.names.get(hash)) |known| {
            return if (std.mem.eql(u8, known, name)) hash else error.NameCollision;
        }
        const copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(copy);
        try self.names.put(self.allocator, hash, copy);
        return hash;
    }
};
