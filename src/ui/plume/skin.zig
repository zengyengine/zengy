//! Style layers of one node. See `style.zig` for the layers and their order.
//!
//! Every node that Plume creates has a `Skin`. Widget code opens the nodes it is about to paint,
//! writes the built-in look and closes them; closing adds the style sheet, the widget style and
//! the values that the application wrote itself.

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const color = @import("ui_widgets").color;
const theme = @import("theme.zig");
const style = @import("style.zig");
const tokens = @import("tokens.zig");
const rounded = @import("rounded_corners.zig");

const Part = style.Part;
const PartStyle = style.PartStyle;

/// Colour with the theme reference behind it; `ref` is `0` for a fixed colour.
pub const PaintValue = struct { color: graphics.Color, ref: u32 };

const Width = struct { fixed: ?f32, spec: ?ui_core.SizeSpec };

/// Values that style layers control.
pub const Look = struct {
    bg: PaintValue,
    text: PaintValue,
    border: PaintValue,
    icon: PaintValue,
    caret: ?graphics.Color,
    selection: ?graphics.Color,
    border_widths: [4]f32,
    corner_radii: [4]f32,
    padding: ui_core.Edges,
    gap: f32,
    width: Width,
    height: ?f32,
    min_width: f32,
    min_height: f32,
    font_scale: f32,
    font: style.Font,
    icon_size: f32,
    opacity: f32,
    shadow: ?ui_core.ShadowSpec,

    fn of(node: *const ui_core.UiNode) Look {
        const s = &node.style;
        const has_icon = node.paint_extra == .icon;
        return .{
            .bg = .{ .color = s.bg_color, .ref = s.bg_ref },
            .text = .{ .color = s.text_color, .ref = s.text_ref },
            .border = .{ .color = s.border_color, .ref = s.border_ref },
            .icon = .{ .color = if (has_icon) node.paint_extra.icon.color else transparent, .ref = s.icon_ref },
            .caret = s.caret_color,
            .selection = s.selection_color,
            .border_widths = s.border_widths,
            .corner_radii = s.corner_radii,
            .padding = s.resolvedPadding(),
            .gap = s.gap,
            .width = .{ .fixed = s.width, .spec = s.width_spec },
            .height = s.height,
            .min_width = s.min_width,
            .min_height = s.min_height,
            .font_scale = s.font_scale,
            .font = .{ .id = s.font_id, .handle = s.font_handle },
            .icon_size = if (has_icon) node.paint_extra.icon.size else 0,
            .opacity = s.opacity,
            .shadow = s.shadow,
        };
    }

    /// Writes the look to `node` and reports what changed.
    fn write(self: *const Look, tree: *ui_core.UiTree, node: *ui_core.UiNode) void {
        const old = Look.of(node);
        if (std.meta.eql(old, self.*)) return;
        const s = &node.style;
        s.bg_color = self.bg.color;
        s.bg_ref = self.bg.ref;
        s.text_color = self.text.color;
        s.text_ref = self.text.ref;
        s.border_color = self.border.color;
        s.border_ref = self.border.ref;
        s.icon_ref = self.icon.ref;
        if (node.paint_extra == .icon) {
            node.paint_extra.icon.color = self.icon.color;
            node.paint_extra.icon.size = self.icon_size;
        }
        s.caret_color = self.caret;
        s.selection_color = self.selection;
        s.border_widths = self.border_widths;
        s.corner_radii = self.corner_radii;
        if (!std.meta.eql(old.padding, self.padding)) s.padding_edges = self.padding;
        s.gap = self.gap;
        s.width = self.width.fixed;
        s.width_spec = self.width.spec;
        s.height = self.height;
        s.min_width = self.min_width;
        s.min_height = self.min_height;
        s.font_scale = self.font_scale;
        s.font_id = self.font.id;
        s.font_handle = self.font.handle;
        s.opacity = self.opacity;
        s.shadow = self.shadow;
        tree.markPaintDirty();
    }

    /// Whether moving from `a` to `b` moves or resizes something.
    fn layoutDiffers(a: *const Look, b: *const Look) bool {
        inline for (.{ "padding", "gap", "width", "height", "min_width", "min_height", "font_scale", "font" }) |name| {
            if (!std.meta.eql(@field(a, name), @field(b, name))) return true;
        }
        return false;
    }
};

const transparent: graphics.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

/// One value of a `Look`.
pub const Field = std.meta.FieldEnum(Look);
/// Set of `Look` values.
pub const FieldSet = std.EnumSet(Field);

/// Interaction state of the widget that a node belongs to.
pub const States = packed struct {
    hovered: bool = false,
    pressed: bool = false,
    focused: bool = false,
    disabled: bool = false,
    checked: bool = false,

    /// Reads the state flags of `node`.
    pub fn of(node: *const ui_core.UiNode) States {
        return .{
            .hovered = node.hovered,
            .pressed = node.pressed,
            .focused = node.focused,
            .disabled = node.disabled,
            .checked = node.checked or node.selected,
        };
    }
};

/// A length taken from the theme: `metric * scale + add`.
pub const Size = struct {
    metric: theme.MetricId,
    scale: f32 = 1,
    add: f32 = 0,

    /// Current length.
    pub fn in(self: Size, metrics: *const theme.Metrics) f32 {
        return @max(0, metrics.get(self.metric) * self.scale + self.add);
    }
};

/// Links between a node and the theme, given when the node is created.
pub const Spec = struct {
    part: Part = .none,
    width: ?Size = null,
    height: ?Size = null,
    min_width: ?Size = null,
    min_height: ?Size = null,
    font: ?theme.MetricId = null,
    radius: ?Size = null,
    /// Corners that a radius applies to.
    corners: rounded.RoundedCorners = .all,
    icon_size: ?Size = null,

    fn apply(self: *const Spec, look: *Look, m: *const theme.Metrics) void {
        if (self.width) |s| look.width.fixed = s.in(m);
        if (self.height) |s| look.height = s.in(m);
        if (self.min_width) |s| look.min_width = s.in(m);
        if (self.min_height) |s| look.min_height = s.in(m);
        if (self.font) |id| look.font_scale = m.get(id);
        if (self.radius) |s| look.corner_radii = self.corners.toRadii(s.in(m));
        if (self.icon_size) |s| look.icon_size = s.in(m);
    }
};

/// Style layers of one node.
pub const Skin = struct {
    th: *const theme.UiTheme,
    spec: Spec,
    class: style.NameHash = 0,
    override: ?*PartStyle = null,
    states: States = .{},
    /// Built-in look, as the widget last painted it.
    base: Look,
    /// What `close` last wrote. Any difference was written by the application.
    written: Look,
    /// Values that belong to the application.
    app: Look,
    owned: FieldSet = .empty,
    /// Built-in values that currently express a state, which a `normal` patch must not hide.
    emphasis: FieldSet = .empty,
    /// Emphasis that also wins over values of the application, so that focus stays visible.
    focus_border: bool = false,
    /// Multiplies the alpha of the background, for fade animations.
    fade: f32 = 1,
    /// `setTheme` was called here: nodes created below use this theme.
    scope: bool = false,
    /// A sync hook of the widget repaints the node every frame.
    managed: bool = false,
    /// A layer has a look for some interaction state.
    reactive: bool = false,
    is_open: bool = false,
    /// `th` is watched: `sync.watchTheme` repaints this node when it changes.
    watched: bool = false,
    /// Inputs of the last paint by the widget, see `steady`.
    key: ?u64 = null,

    fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *Skin = @ptrCast(@alignCast(raw));
        if (self.override) |override| allocator.destroy(override);
        allocator.destroy(self);
    }

    fn level(self: *const Skin) theme.SurfaceLevel {
        for ([_]u32{ self.base.bg.ref, self.base.text.ref, self.base.border.ref, self.base.icon.ref }) |ref| {
            if (theme.refLevel(ref)) |found| return found;
        }
        return .higher;
    }

    /// Finds values that the application changed since the last `close`.
    fn observe(self: *Skin, node: *const ui_core.UiNode) void {
        const now = Look.of(node);
        inline for (comptime std.meta.fieldNames(Look)) |name| {
            const field = @field(Field, name);
            const value = @field(now, name);
            const last = @field(self.written, name);
            if (!std.meta.eql(value, last)) {
                if (@TypeOf(value) == PaintValue) {
                    // A new reference is a token of the application's choice. A new colour is fixed.
                    const chosen: PaintValue = if (value.ref != last.ref) value else .{ .color = value.color, .ref = 0 };
                    @field(self.app, name) = chosen;
                    const base = @field(self.base, name);
                    const themed = if (base.ref == 0) null else self.th.resolveRef(base.ref);
                    const same = chosen.ref == 0 or chosen.ref == base.ref;
                    self.owned.setPresent(field, !(same and themed != null and std.meta.eql(themed.?, value.color)));
                } else {
                    @field(self.app, name) = value;
                    self.owned.insert(field);
                }
            }
        }
    }

    /// The built-in look with current theme values.
    fn themedBase(self: *const Skin) Look {
        var out = self.base;
        inline for (.{ "bg", "text", "border", "icon" }) |name| {
            if (self.th.resolveRef(@field(out, name).ref)) |found| @field(out, name).color = found;
        }
        self.spec.apply(&out, &self.th.metrics);
        return out;
    }

    /// Adds the layers above the built-in look.
    fn compose(self: *Skin) Look {
        var out = self.base;
        const m = &self.th.metrics;
        for (&out.border_widths) |*w| w.* *= m.border_width;
        inline for (.{ "top", "right", "bottom", "left" }) |side| @field(out.padding, side) *= m.spacing;
        out.gap *= m.spacing;
        if (out.icon_size > 0 and m.icon_scale != 1) {
            out.icon_size *= m.icon_scale;
            if (out.width.fixed) |*w| w.* *= m.icon_scale;
            if (out.height) |*h| h.* *= m.icon_scale;
            out.min_height *= m.icon_scale;
        }
        if (out.font.id == 0 and out.font.handle == null) out.font = self.th.font;
        const lvl = self.level();
        switch (self.spec.part) {
            .text_input, .textarea, .number_value => {
                out.caret = self.th.color(.field_cursor, lvl);
                out.selection = self.th.color(.field_selection, lvl);
            },
            else => {},
        }

        var layering: Layering = .{ .skin = self, .level = lvl };
        if (self.th.sheet) |sheet| {
            if (sheet.rule(0, self.spec.part)) |rule| layering.add(&out, rule);
            if (self.class != 0) {
                if (sheet.rule(self.class, self.spec.part)) |rule| layering.add(&out, rule);
            }
        }
        if (self.override) |override| layering.add(&out, override);
        if (layering.resting_bg and self.spec.part.reactsToPointer() and out.bg.color.a > 0) {
            const s = self.states;
            const amount: f32 = if (s.disabled) 0 else if (s.pressed) 0.14 else if (s.hovered) 0.07 else 0;
            if (amount > 0) {
                const c = out.bg.color;
                const bright = 0.30 * c.r + 0.59 * c.g + 0.11 * c.b > 0.55;
                out.bg = .{ .color = if (bright) color.darker(c, amount) else color.lighter(c, amount), .ref = 0 };
            }
        }

        self.reactive = layering.reactive or (layering.resting_bg and self.spec.part.reactsToPointer());
        const icon_follows_text = !layering.icon_set and std.meta.eql(self.base.icon.color, self.base.text.color);
        inline for (comptime std.meta.fieldNames(Look)) |name| {
            const field = @field(Field, name);
            const keep = field == .border and self.focus_border;
            if (self.owned.contains(field) and !keep) {
                @field(out, name) = @field(self.app, name);
                if (@TypeOf(@field(out, name)) == PaintValue) {
                    if (self.th.resolveRef(@field(out, name).ref)) |found| @field(out, name).color = found;
                }
            }
        }
        if (icon_follows_text and !self.owned.contains(.icon)) out.icon = out.text;
        out.bg.color.a *= self.fade;
        return out;
    }
};

const Layering = struct {
    skin: *const Skin,
    level: theme.SurfaceLevel,
    /// The background comes from a patch that says nothing about the pointer.
    resting_bg: bool = false,
    icon_set: bool = false,
    reactive: bool = false,

    fn add(self: *Layering, out: *Look, rule: *const PartStyle) void {
        const s = self.skin.states;
        inline for (.{ "checked", "hover", "pressed", "focus", "disabled" }) |state| {
            if (!@field(rule, state).isEmpty()) self.reactive = true;
        }
        self.patch(out, &rule.normal, self.skin.emphasis, true);
        if (s.checked) self.patch(out, &rule.checked, .empty, true);
        if (s.hovered and !s.disabled) self.patch(out, &rule.hover, .empty, false);
        if (s.pressed and !s.disabled) self.patch(out, &rule.pressed, .empty, false);
        if (s.focused) self.patch(out, &rule.focus, .empty, true);
        if (s.disabled) self.patch(out, &rule.disabled, .empty, false);
    }

    fn patch(self: *Layering, out: *Look, p: *const style.Patch, skip: FieldSet, resting: bool) void {
        const th = self.skin.th;
        inline for (.{ "bg", "text", "border", "icon" }) |name| {
            if (@field(p, name)) |value| {
                if (!skip.contains(@field(Field, name))) {
                    @field(out, name) = resolvePaint(th, value, self.level);
                    if (comptime std.mem.eql(u8, name, "bg")) self.resting_bg = resting;
                    if (comptime std.mem.eql(u8, name, "icon")) self.icon_set = true;
                }
            }
        }
        if (p.caret) |value| out.caret = resolvePaint(th, value, self.level).color;
        if (p.selection) |value| out.selection = resolvePaint(th, value, self.level).color;
        if (p.border_width) |w| out.border_widths = @splat(w);
        if (p.border_widths) |w| out.border_widths = w;
        if (p.radius) |r| out.corner_radii = self.skin.spec.corners.toRadii(r);
        if (p.corner_radii) |r| out.corner_radii = r;
        if (p.padding) |v| out.padding = v;
        if (p.gap) |v| out.gap = v;
        if (p.width) |v| out.width = .{ .fixed = null, .spec = v };
        if (p.height) |v| {
            out.height = v;
            out.min_height = @min(out.min_height, v);
        }
        if (p.min_width) |v| out.min_width = v;
        if (p.min_height) |v| out.min_height = v;
        if (p.font_size) |px| out.font_scale = px / theme.pixels_per_font_scale;
        if (p.font) |v| out.font = v;
        if (p.icon_size) |v| out.icon_size = v;
        if (p.opacity) |v| out.opacity = v;
        if (p.shadow) |v| out.shadow = v;
    }
};

fn resolvePaint(th: *const theme.UiTheme, value: style.Paint, level: theme.SurfaceLevel) PaintValue {
    const ref = switch (value) {
        .color => |c| return .{ .color = c, .ref = 0 },
        .token => |t| theme.ref(t, level),
        .semantic => |t| theme.semanticRef(t, level),
        .custom => |hash| theme.customRef(hash),
    };
    return .{ .color = th.resolveRef(ref) orelse theme.missing_color, .ref = ref };
}

/// Returns the skin of a node, or `null` for a node that Plume did not create.
pub fn of(tree: *const ui_core.UiTree, idx: usize) ?*Skin {
    if (idx >= tree.nodes.items.len or !tree.nodes.items[idx].alive) return null;
    const holder = tree.nodes.items[idx].skin orelse return null;
    if (holder.destroy != &Skin.destroy) return null;
    return @ptrCast(@alignCast(holder.ptr));
}

/// Creates a node whose look follows `th`, its style sheet and the metrics named in `spec`. Below
/// a node with its own theme (see `setTheme`) that theme is used instead. The theme must outlive
/// the node. The node takes the style class of its parent.
pub fn create(
    tree: *ui_core.UiTree,
    th: *const theme.UiTheme,
    parent: ?usize,
    desc: ui_core.UiNodeDescriptor,
    spec: Spec,
) !usize {
    const idx = try tree.createNode(parent, desc);
    errdefer tree.removeSubtree(idx);
    try attach(tree, idx, scopeTheme(tree, parent) orelse th, spec);
    const from = of(tree, parent orelse return idx) orelse return idx;
    if (from.class != 0) {
        of(tree, idx).?.class = from.class;
        refresh(tree, idx);
    }
    return idx;
}

/// Like `create`, with the theme of the nearest ancestor. Without one, the node only takes the
/// default metrics.
pub fn createInherited(tree: *ui_core.UiTree, parent: ?usize, desc: ui_core.UiNodeDescriptor, spec: Spec) !usize {
    if (inheritedTheme(tree, parent)) |th| return create(tree, th, parent, desc, spec);
    const idx = try tree.createNode(parent, desc);
    var look = Look.of(&tree.nodes.items[idx]);
    spec.apply(&look, &.{});
    look.write(tree, &tree.nodes.items[idx]);
    return idx;
}

/// Theme of `start` or of its nearest ancestor that has one.
pub fn inheritedTheme(tree: *const ui_core.UiTree, start: ?usize) ?*const theme.UiTheme {
    var cur = start;
    var steps: usize = 0;
    while (cur) |i| : (steps += 1) {
        if (of(tree, i)) |skin| return skin.th;
        if (steps > tree.nodes.items.len) return null;
        cur = tree.logicalParent(i);
    }
    return null;
}

fn scopeTheme(tree: *const ui_core.UiTree, start: ?usize) ?*const theme.UiTheme {
    var cur = start;
    var steps: usize = 0;
    while (cur) |i| : (steps += 1) {
        if (of(tree, i)) |skin| {
            if (skin.scope) return skin.th;
        }
        if (steps > tree.nodes.items.len) return null;
        cur = tree.logicalParent(i);
    }
    return null;
}

/// `UiTree.setOwner` for a popup, which then also takes the scoped theme and class of its owner.
pub fn setOwner(tree: *ui_core.UiTree, idx: usize, owner: ?usize) void {
    tree.setOwner(idx, owner);
    const skin = of(tree, idx) orelse return;
    if (scopeTheme(tree, owner)) |th| skin.th = th;
    if (of(tree, owner orelse return)) |from| skin.class = from.class;
    refresh(tree, idx);
}

/// Gives an existing node a skin. Its current look becomes the built-in one. A node that has a
/// skin keeps it.
pub fn attach(tree: *ui_core.UiTree, idx: usize, th: *const theme.UiTheme, spec: Spec) !void {
    if (of(tree, idx) != null) return;
    const node = &tree.nodes.items[idx];
    if (node.skin != null) return error.NodeHasForeignSkin;
    const skin = try tree.allocator.create(Skin);
    const look = Look.of(node);
    skin.* = .{ .th = th, .spec = spec, .base = look, .written = look, .app = look, .states = .of(node) };
    node.skin = .{ .ptr = skin, .destroy = Skin.destroy };
    refresh(tree, idx);
}

/// Prepares a node for its widget to write the built-in look.
pub fn open(tree: *ui_core.UiTree, idx: usize) void {
    const skin = of(tree, idx) orelse return;
    if (skin.is_open) return;
    const node = &tree.nodes.items[idx];
    skin.observe(node);
    // Visible values change again in `close`, which alone decides about dirty flags.
    const dirty = tree.dirty;
    skin.themedBase().write(tree, node);
    tree.dirty = dirty;
    skin.emphasis = .empty;
    skin.focus_border = false;
    skin.key = null;
    skin.is_open = true;
}

/// Takes what the widget wrote as the built-in look and applies the other layers.
pub fn close(tree: *ui_core.UiTree, idx: usize, states: States) void {
    const skin = of(tree, idx) orelse return;
    if (!skin.is_open) return;
    const node = &tree.nodes.items[idx];
    skin.is_open = false;
    skin.states = states;
    skin.base = Look.of(node);
    const last = skin.written;
    const out = skin.compose();
    const dirty = tree.dirty;
    out.write(tree, node);
    tree.dirty = dirty;
    skin.written = Look.of(node);
    if (Look.layoutDiffers(&last, &skin.written)) tree.markLayoutDirty();
    if (!std.meta.eql(last, skin.written)) tree.markPaintDirty();
}

/// True when painting the node again would give what it shows now: the same `states` and `key` as
/// when `settle` was called, a watched theme, and nothing written by the application since.
pub fn steady(tree: *const ui_core.UiTree, idx: usize, states: States, key: u64) bool {
    const skin = of(tree, idx) orelse return false;
    if (!skin.watched or skin.key == null or skin.key.? != key or skin.states != states) return false;
    return std.meta.eql(Look.of(&tree.nodes.items[idx]), skin.written);
}

/// Records what a finished paint depended on besides the states and the theme. `key` must differ
/// for every other input of the paint.
pub fn settle(tree: *ui_core.UiTree, idx: usize, key: u64) void {
    if (of(tree, idx)) |skin| skin.key = key;
}

/// Writes a themed built-in colour, or none for `null`. Call it between `open` and `close`. `th`
/// is used for nodes without a skin.
pub fn paint(tree: *ui_core.UiTree, idx: usize, th: *const theme.UiTheme, comptime field: enum { bg, text, border, icon }, token: ?tokens.ThemeToken, level: theme.SurfaceLevel) void {
    const node = &tree.nodes.items[idx];
    const ref: u32 = if (token) |t| theme.ref(t, level) else 0;
    const own = if (of(tree, idx)) |skin| skin.th else th;
    const value = if (token) |t| own.color(t, level) else transparent;
    switch (field) {
        .bg => {
            node.style.bg_color = value;
            node.style.bg_ref = ref;
        },
        .text => {
            node.style.text_color = value;
            node.style.text_ref = ref;
        },
        .border => {
            node.style.border_color = value;
            node.style.border_ref = ref;
        },
        .icon => {
            if (node.paint_extra == .icon) node.paint_extra.icon.color = value;
            node.style.icon_ref = ref;
        },
    }
}

/// Surface level that the built-in colours of a node use.
pub fn levelOf(tree: *const ui_core.UiTree, idx: usize) theme.SurfaceLevel {
    if (of(tree, idx)) |skin| return skin.level();
    const s = &tree.nodes.items[idx].style;
    return theme.refLevel(s.bg_ref) orelse theme.refLevel(s.text_ref) orelse .higher;
}

/// Changes which rules of the style sheet apply to a node.
pub fn setPart(tree: *ui_core.UiTree, idx: usize, part: Part) void {
    const skin = of(tree, idx) orelse return;
    if (skin.spec.part == part) return;
    skin.spec.part = part;
    skin.key = null;
}

/// Fades the background of a node: `0` is transparent, `1` is the full colour.
pub fn setFade(tree: *ui_core.UiTree, idx: usize, amount: f32) void {
    const skin = of(tree, idx) orelse return;
    if (skin.fade == amount) return;
    skin.fade = amount;
    refresh(tree, idx);
}

/// Marks built-in values that currently show a state such as checked or disabled.
pub fn emphasize(tree: *ui_core.UiTree, idx: usize, comptime fields: []const Field) void {
    const skin = of(tree, idx) orelse return;
    inline for (fields) |field| skin.emphasis.insert(field);
}

/// Marks the border as the focus indicator, which stays visible over a custom border.
pub fn emphasizeFocus(tree: *ui_core.UiTree, idx: usize) void {
    const skin = of(tree, idx) orelse return;
    skin.emphasis.insert(.border);
    skin.focus_border = true;
}

/// Applies all layers again, with the state flags of the node when its widget does not track them.
pub fn refresh(tree: *ui_core.UiTree, idx: usize) void {
    const skin = of(tree, idx) orelse return;
    if (skin.is_open) return;
    const key = skin.key;
    const emphasis = skin.emphasis;
    const focus_border = skin.focus_border;
    open(tree, idx);
    skin.emphasis = emphasis;
    skin.focus_border = focus_border;
    close(tree, idx, skin.states);
    skin.key = key;
}

/// Makes the current values of the node its built-in look. Widget code calls this after it
/// adjusts a node that another constructor made.
pub fn rebase(tree: *ui_core.UiTree, idx: usize) void {
    const skin = of(tree, idx) orelse return;
    const node = &tree.nodes.items[idx];
    const now = Look.of(node);
    inline for (comptime std.meta.fieldNames(Look)) |name| {
        if (!std.meta.eql(@field(now, name), @field(skin.written, name))) {
            if (comptime std.mem.eql(u8, name, "padding")) {
                // Untouched sides are already scaled by the metrics and keep their built-in value.
                inline for (.{ "top", "right", "bottom", "left" }) |side| {
                    if (@field(now.padding, side) != @field(skin.written.padding, side)) {
                        @field(skin.base.padding, side) = @field(now.padding, side);
                    }
                }
            } else {
                @field(skin.base, name) = @field(now, name);
            }
            skin.owned.remove(@field(Field, name));
            inline for (.{ "width", "height", "min_width", "min_height", "icon_size" }) |size| {
                if (comptime std.mem.eql(u8, name, size)) @field(skin.spec, size) = null;
            }
        }
    }
    skin.written = now;
    skin.key = null;
    refresh(tree, idx);
}

/// Styles one node. The style replaces an earlier one, and wins over values that the application
/// wrote to `UiNode.style` before.
pub fn setStyle(tree: *ui_core.UiTree, node: ui_core.UiNodeId, value: PartStyle) !void {
    const idx = tree.resolveId(node) orelse return error.InvalidNode;
    const skin = of(tree, idx) orelse return error.NodeHasNoSkin;
    if (skin.override) |override| {
        override.* = value;
    } else if (!value.isEmpty()) {
        const override = try tree.allocator.create(PartStyle);
        override.* = value;
        skin.override = override;
    }
    skin.owned = .empty;
    // `refresh` would claim the old values again.
    skin.written = Look.of(&tree.nodes.items[idx]);
    refresh(tree, idx);
}

/// Gives back every value that the application wrote to the node, so that the theme and the
/// styles decide again.
pub fn release(tree: *ui_core.UiTree, node: ui_core.UiNodeId) void {
    const idx = tree.resolveId(node) orelse return;
    const skin = of(tree, idx) orelse return;
    skin.owned = .empty;
    skin.written = Look.of(&tree.nodes.items[idx]);
    refresh(tree, idx);
}

/// Calls `visit` for `root`, its descendants and the popups they own.
fn walk(tree: *ui_core.UiTree, root: usize, context: anytype, comptime visit: fn (@TypeOf(context), *ui_core.UiTree, usize) anyerror!void) !void {
    if (root >= tree.nodes.items.len or !tree.nodes.items[root].alive) return error.InvalidNode;
    try walkChildren(tree, root, context, visit);
    for (tree.roots.items) |popup| {
        var cur = tree.logicalParent(popup);
        var steps: usize = 0;
        while (cur) |i| : (steps += 1) {
            if (i == root) {
                try walkChildren(tree, popup, context, visit);
                break;
            }
            if (steps > tree.nodes.items.len) break;
            cur = tree.logicalParent(i);
        }
    }
}

fn walkChildren(tree: *ui_core.UiTree, idx: usize, context: anytype, comptime visit: fn (@TypeOf(context), *ui_core.UiTree, usize) anyerror!void) !void {
    try visit(context, tree, idx);
    for (tree.nodes.items[idx].children.items) |child| try walkChildren(tree, child, context, visit);
}

/// Style of one node of a widget, for `dress`.
pub const Garment = struct { usize, ?*const PartStyle };

/// Applies the `class` and `style` properties of a widget after its nodes exist.
pub fn dress(tree: *ui_core.UiTree, root: usize, class: []const u8, parts: []const Garment) !void {
    if (class.len > 0) try setClass(tree, root, class);
    for (parts) |part| {
        const value = part[1] orelse continue;
        try setStyle(tree, tree.idOf(part[0]) orelse return error.InvalidNode, value.*);
    }
}

/// Styles every `part` below `root`, including `root` and popups that belong to it. Returns how
/// many nodes have the part.
pub fn setPartStyle(tree: *ui_core.UiTree, root: usize, part: Part, value: PartStyle) !usize {
    const Visit = struct {
        part: Part,
        value: *const PartStyle,
        count: usize = 0,
        fn one(self: *@This(), t: *ui_core.UiTree, i: usize) anyerror!void {
            const skin = of(t, i) orelse return;
            if (skin.spec.part != self.part) return;
            try setStyle(t, t.idOf(i).?, self.value.*);
            self.count += 1;
        }
    };
    var visit: Visit = .{ .part = part, .value = &value };
    try walk(tree, root, &visit, Visit.one);
    return visit.count;
}

/// Finds the first `part` below `root`, including `root`.
pub fn findPart(tree: *const ui_core.UiTree, root: usize, part: Part) ?ui_core.UiNodeId {
    if (of(tree, root)) |skin| {
        if (skin.spec.part == part) return tree.idOf(root);
    }
    if (root >= tree.nodes.items.len or !tree.nodes.items[root].alive) return null;
    for (tree.nodes.items[root].children.items) |child| {
        if (findPart(tree, child, part)) |found| return found;
    }
    return null;
}

/// Gives `root` and everything below it a style class. An empty name removes the class.
pub fn setClass(tree: *ui_core.UiTree, root: usize, class: []const u8) !void {
    const Visit = struct {
        fn one(hash: style.NameHash, t: *ui_core.UiTree, i: usize) anyerror!void {
            const skin = of(t, i) orelse return;
            skin.class = hash;
            refresh(t, i);
        }
    };
    const hash: style.NameHash = if (class.len == 0) 0 else style.nameHash(class);
    try walk(tree, root, hash, Visit.one);
}

/// Switches `root` and everything below it to another theme, also for nodes created there later.
/// `th` must outlive them. Call `sync.watchTheme` for `th` if it can change.
pub fn setTheme(tree: *ui_core.UiTree, root: usize, th: *const theme.UiTheme) !void {
    const Visit = struct {
        fn one(new: *const theme.UiTheme, t: *ui_core.UiTree, i: usize) anyerror!void {
            const skin = of(t, i) orelse return;
            skin.observe(&t.nodes.items[i]);
            skin.th = new;
            refresh(t, i);
        }
    };
    if (of(tree, root) == null) {
        if (root >= tree.nodes.items.len or !tree.nodes.items[root].alive) return error.InvalidNode;
        // A node of the application keeps its own look and only carries the theme.
        try attach(tree, root, th, .{});
        const own = of(tree, root).?;
        own.owned = .full;
        own.base.write(tree, &tree.nodes.items[root]);
        own.app = own.base;
        own.written = Look.of(&tree.nodes.items[root]);
    }
    of(tree, root).?.scope = true;
    try walk(tree, root, th, Visit.one);
}
