//! Optional Syntax-Agnostic Retained UI Core (`official.ui.core`).
//!
//! Provides a retained, cache-friendly `UiTree` IR (`engine.ui.tree/1`) with:
//! - Generational `UiNodeId` handles and subtree removal.
//! - Flex-like layout (`column`/`row`, `SizeSpec`, `AlignItems`, `JustifyContent`, `PositionMode`).
//! - Layered hit testing & painting (`.base`, `.overlay`, `.modal`) with nested `clip_push`/`clip_pop`.
//! - Pointer hover/press/capture, scroll, keyboard `Tab` navigation, and `ui.action` events.
//! - Backend-neutral output via `graphics.DrawCommand`.

const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const text_layout = @import("text");

/// Drag-and-drop payload and transaction validation helpers.
pub const drag_drop = @import("drag_drop.zig");
/// Modal focus stack, directional navigation, and tooltip clamping.
pub const focus = @import("focus.zig");
/// Change-driven typed bindings and virtualized grid windowing.
pub const binding = @import("binding.zig");
/// Lightweight rich-text span parser with safe malformed markup escaping.
pub const rich_text = @import("rich_text.zig");
/// Keyed localization lookup table with fallback and parameter formatting.
pub const localization = @import("localization.zig");
/// Eased UI property transitions and reduced-motion support.
pub const transitions = @import("transitions.zig");
/// World-space 3D anchor to 2D screen indicator projection.
pub const world_anchor = @import("world_anchor.zig");
/// Stack-based screen router (`UiRouter`) and auto-expiring notification queue (`ToastQueue`).
pub const router = @import("router.zig");
/// Semantic design tokens and runtime theme presets (`UiTheme`).
pub const theme = @import("theme.zig");
/// Headless UI testing harness (`UiTestHarness`).
pub const test_harness = @import("test_harness.zig");
/// Ordered capture/target/bubble event router (`EventRouter`).
pub const event_router = @import("event_router.zig");
/// Extensible custom component and behavior contract (`BehaviorDescriptor`, `BehaviorHost`).
pub const behavior = @import("behavior.zig");
/// UI material handles, blend modes, image-fit geometry, and generational material registry.
pub const material = @import("material.zig");
/// General 2D retained-command canvas (`UiCanvas`).
pub const canvas = @import("canvas.zig");
/// Generational font handle registry and metric scaling helpers (`FontRegistry`).
pub const fonts = @import("fonts.zig");
/// UI surface handles, modes, generational surface registry, and planar UV mapping.
pub const surface = @import("surface.zig");
/// Headless semantic accessibility snapshot builder for `UiTree`.
pub const accessibility = @import("accessibility.zig");
/// Unified UI runtime coordinating tree, events, behaviors, bindings, transitions, router, and toasts.
pub const runtime = @import("runtime.zig");
/// Reusable UI component templates, scoped local IDs, slot injection, and lifecycle hooks.
pub const template = @import("template.zig");

/// Clamps a layout size between a style minimum and maximum. Unlike `std.math.clamp`, it accepts a lower
/// bound above the upper one (a `min_width` wider than the space available or than `max_width`): the minimum
/// wins, as in CSS. For ordered bounds the result is identical to `std.math.clamp`.
fn clampSize(value: f32, lower: f32, upper: f32) f32 {
    return @max(lower, @min(value, upper));
}

fn measureTextSimple(txt: []const u8, scale: f32) struct { width: f32, height: f32 } {
    const s = if (scale > 0.0) scale else 1.0;
    const adv = 4.4 * s;
    const line_h = 8.0 * s;
    var max_w: f32 = 0;
    var cur_w: f32 = 0;
    var lines: f32 = 1;
    // Width follows graphemes. A combining mark stays in its base and adds no cell.
    var i: usize = 0;
    while (i < txt.len) {
        const cluster_end = text_layout.clusters.nextGrapheme(txt, i);
        var scan = i;
        const first = text_layout.nextCodepoint(txt, &scan);
        if (first == '\n' or first == '\r') {
            if (cur_w > max_w) max_w = cur_w;
            cur_w = 0;
            lines += 1;
        } else {
            var cursor = i;
            while (cursor < cluster_end) {
                const start = cursor;
                const glyph = text_layout.nextCodepoint(txt, &cursor);
                if (start == i or !text_layout.clusters.extendsGrapheme(glyph)) cur_w += adv;
            }
        }
        i = cluster_end;
    }
    if (cur_w > max_w) max_w = cur_w;
    return .{ .width = max_w, .height = lines * line_h };
}

/// Module owner identifier for `official.ui.core`.
pub const MODULE_OWNER_ID: u64 = 2003;

/// Semantic node kinds stored in `UiTree`.
pub const NodeKind = enum {
    panel,
    label,
    button,
    textbox,
    virtual_list,
    custom,
};

/// Main-axis layout direction for child nodes.
pub const FlexDirection = enum {
    column,
    row,
};

/// Cross-axis alignment for child nodes.
pub const AlignItems = enum {
    start,
    center,
    end,
    stretch,
};

/// Main-axis distribution for child nodes.
pub const JustifyContent = enum {
    start,
    center,
    end,
    space_between,
};

/// Positioning mode for a node inside its parent.
pub const PositionMode = enum {
    /// Placed by the layout of the parent.
    relative,
    /// Placed inside the parent box, out of its flow.
    absolute,
    /// Placed inside the viewport, out of the flow of the parent. The parent still owns the node and passes on its
    /// visibility and opacity, but its scroll offset, transform and clipping have no effect. Painted like a portal.
    fixed,
    /// Placed inside the text of a `rich_text` parent, where the markup has `[node=id]` with the ID of this node. The
    /// line grows to its height. A node that the text does not name stays at the start of the text.
    in_text,
};

/// Container child arrangement algorithm.
pub const LayoutMode = enum {
    flex,
    grid,
    radial,
};

/// Configuration for radial/pie containers (`LayoutMode.radial`).
pub const RadialSpec = struct {
    radius: f32 = 80.0,
    start_angle_rad: f32 = -std.math.pi * 0.5,
    sweep_angle_rad: f32 = std.math.pi * 2.0,
};

/// Configuration for grid containers (`LayoutMode.grid`).
pub const GridSpec = struct {
    columns: u16 = 1,
    column_gap: f32 = 4,
    row_gap: f32 = 4,
    cell_width: ?f32 = null,
    cell_height: ?f32 = null,
};

/// Nine-point viewport/parent anchor for `.absolute` overlays.
pub const Anchor = enum {
    none,
    top_left,
    top_center,
    top_right,
    center_left,
    center,
    center_right,
    bottom_left,
    bottom_center,
    bottom_right,
};

/// Nine-slice border insets (pixels in source texture space).
pub const NineSlice = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    tex_w: f32 = 0,
    tex_h: f32 = 0,
};

/// Normalized UV sub-region inside an image or atlas texture.
pub const TextureRegion = struct {
    u0: f32 = 0,
    v0: f32 = 0,
    u1: f32 = 1,
    v1: f32 = 1,
    texture_id: u64 = 0,
};

/// Subtree invalidation flags so retained trees avoid unnecessary full rebuilds.
pub const DirtyFlags = struct {
    layout: bool = true,
    paint: bool = true,
    input: bool = true,
};

/// Drop-shadow specification rendered behind a `UiNode`.
pub const ShadowSpec = struct {
    offset_x: f32 = 0,
    offset_y: f32 = 4,
    spread: f32 = 2,
    color: graphics.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0.35 },
};

/// Per-node 2D local transform applied during painting and inverse-mapped in `hitTest`.
pub const UiTransform2D = struct {
    translate_x: f32 = 0,
    translate_y: f32 = 0,
    scale_x: f32 = 1.0,
    scale_y: f32 = 1.0,
};

/// Horizontal text alignment within a node's inner box.
pub const TextAlign = enum {
    left,
    center,
    right,
};

/// Text overflow policy when text exceeds the node's inner width.
pub const TextOverflow = enum {
    clip,
    ellipsis,
    wrap,
    shrink_to_fit,
};

/// Paint and hit-test layer priority.
pub const UiLayer = enum(u8) {
    base = 0,
    overlay = 1,
    modal = 2,
};

/// Cursor hint requested when the pointer hovers or captures a node.
pub const CursorHint = enum {
    default,
    pointer,
    text,
    ew_resize,
    ns_resize,
    grab,
    crosshair,
    nwse_resize,
};

/// Dimensional sizing specification.
pub const SizeSpec = union(enum) {
    auto,
    px: f32,
    percent: f32,
    grow: f32,
    /// Multiple of the node's own font size (`UiTree.fontSizePx`).
    em: f32,
    /// Multiple of `UiTree.root_font_px`.
    rem: f32,
};

/// `SizeSpec` with the font-relative units turned into pixels.
const ResolvedSize = union(enum) {
    auto,
    px: f32,
    percent: f32,
    grow: f32,
};

/// Four-sided edge spacing (top, right, bottom, left).
pub const Edges = struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,

    /// Uniform edge spacing on all four sides.
    pub fn all(v: f32) Edges {
        return .{ .top = v, .right = v, .bottom = v, .left = v };
    }

    /// Symmetric horizontal and vertical edge spacing.
    pub fn xy(horiz: f32, vert: f32) Edges {
        return .{ .top = vert, .right = horiz, .bottom = vert, .left = horiz };
    }
};

/// Draws an icon that is not one of `graphics.IconKind`, such as one read from a file.
pub const IconShape = struct {
    /// Passed to `paint`. It must stay valid while a node shows the shape.
    context: *anyopaque,
    /// Draws into the square at `x`, `y` with sides of `size` in window pixels.
    paint: *const fn (
        context: *anyopaque,
        x: f32,
        y: f32,
        size: f32,
        color: graphics.Color,
        out: *std.ArrayList(graphics.DrawCommand),
        allocator: std.mem.Allocator,
    ) anyerror!void,
};

/// Optional specialized visual payload rendered inside a node.
pub const PaintExtra = union(enum) {
    none,
    gradient: struct {
        kind: graphics.GradientKind,
        stops: [4]graphics.Color,
    },
    color_wheel: struct {
        hue_deg: f32,
        ring_width: f32 = 12.0,
    },
    icon: struct {
        kind: graphics.IconKind,
        size: f32,
        color: graphics.Color,
        /// Drawn instead of `kind`.
        shape: ?IconShape = null,
    },
    image: struct {
        texture_id: u64,
        width: f32 = 0,
        height: f32 = 0,
        u0: f32 = 0.0,
        v0: f32 = 0.0,
        u1: f32 = 1.0,
        v1: f32 = 1.0,
        tint: graphics.Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
        fit: material.ImageFit = .center,
    },
    viewport: struct {
        texture_id: u64,
        u0: f32 = 0.0,
        v0: f32 = 0.0,
        u1: f32 = 1.0,
        v1: f32 = 1.0,
    },
};

/// Generational node reference safe across node removal and slot reuse.
pub const UiNodeId = packed struct(u64) {
    index: u32,
    generation: u32,
};

/// Controls how a node and its subtree participate in pointer hit-testing.
pub const PointerEvents = enum {
    /// Normal hit-testing for both children and self (if `pickable`).
    auto,
    /// Skip this node and its entire subtree during hit-testing.
    none,
    /// Test children, but never return this container node itself.
    children_only,
    /// Hit-test children and block pointer events on this node even if not `pickable`.
    block,
};

/// Controls whether flex children wrap onto multiple lines when overflowing the main axis.
pub const FlexWrap = enum {
    nowrap,
    wrap,
};

/// Styling and layout configuration for a `UiNode`.
pub const UiStyle = struct {
    /// Opaque theme reference behind `bg_color`; `0` means a literal colour. See `UiTree.recolor`.
    bg_ref: u32 = 0,
    /// Opaque theme reference behind `text_color`.
    text_ref: u32 = 0,
    /// Opaque theme reference behind `border_color`.
    border_ref: u32 = 0,
    /// Opaque theme reference behind the node's vector icon colour.
    icon_ref: u32 = 0,
    direction: FlexDirection = .column,
    width: ?f32 = null,
    height: ?f32 = null,
    width_spec: ?SizeSpec = null,
    height_spec: ?SizeSpec = null,
    min_width: f32 = 0,
    min_height: f32 = 24,
    max_width: f32 = std.math.inf(f32),
    max_height: f32 = std.math.inf(f32),
    padding: f32 = 8,
    padding_edges: ?Edges = null,
    gap: f32 = 4,
    align_items: AlignItems = .stretch,
    align_self: ?AlignItems = null,
    flex_wrap: FlexWrap = .nowrap,
    flex_shrink: f32 = 0.0,
    margin: Edges = .{},
    justify_content: JustifyContent = .start,
    position: PositionMode = .relative,
    left: ?f32 = null,
    top: ?f32 = null,
    right: ?f32 = null,
    bottom: ?f32 = null,
    clip_children: bool = false,
    visible: bool = true,
    layer: UiLayer = .base,
    bg_color: graphics.Color = .{ .r = 0.08, .g = 0.10, .b = 0.13, .a = 1.0 },
    /// Optional background fill color used when the node is hovered and enabled.
    hover_bg_color: ?graphics.Color = null,
    /// Optional background fill color used when the node is pressed and enabled.
    pressed_bg_color: ?graphics.Color = null,
    /// Optional background fill color used when the node is disabled.
    disabled_bg_color: ?graphics.Color = null,
    text_color: graphics.Color = .{ .r = 0.90, .g = 0.92, .b = 0.94, .a = 1.0 },
    /// Optional text color used when the node is disabled.
    disabled_text_color: ?graphics.Color = null,
    /// Text caret of a `.textbox`; `null` uses the text colour.
    caret_color: ?graphics.Color = null,
    /// Highlight behind selected text of a `.textbox`; `null` uses a translucent blue.
    selection_color: ?graphics.Color = null,
    border_color: graphics.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    /// Optional border stroke color used when the node is hovered and enabled.
    hover_border_color: ?graphics.Color = null,
    /// Optional border stroke color used when the node is pressed and enabled.
    pressed_border_color: ?graphics.Color = null,
    /// Optional border stroke color used when the node is disabled.
    disabled_border_color: ?graphics.Color = null,
    /// Hierarchical opacity multiplier `[0..1]` applied to this node and its subtree.
    opacity: f32 = 1.0,
    /// Optional drop-shadow rendered behind the node.
    shadow: ?ShadowSpec = null,
    /// Vertical pixel offset applied when the node is pressed and enabled.
    pressed_offset_y: f32 = 0.0,
    /// Controls how this node and its subtree participate in pointer hit-testing.
    pointer_events: PointerEvents = .auto,
    /// Local 2D transform applied during painting and hit-testing.
    transform: UiTransform2D = .{},
    border_widths: [4]f32 = .{ 0, 0, 0, 0 },
    /// Corner radii: top left, top right, bottom right, bottom left.
    corner_radii: [4]f32 = .{ 0, 0, 0, 0 },
    /// Vertical radii of elliptical corners; `corner_radii` are then the horizontal ones. Null gives circular corners.
    corner_radii_y: ?[4]f32 = null,
    focus_ring_color: graphics.Color = .{ .r = 0.25, .g = 0.58, .b = 0.96, .a = 0.70 },
    font_scale: f32 = 2.0,
    font_id: u64 = 0,
    font_handle: ?fonts.FontHandle = null,
    font_size_px: ?f32 = null,
    /// Font size as a multiple of `UiTree.root_font_px`. Wins over `font_size_px` and `font_scale`.
    font_size_rem: ?f32 = null,
    text_align: TextAlign = .left,
    /// In a row, size an `.auto` width label or button to its own text and padding even when it
    /// has children, such as an absolutely positioned close button.
    fit_text: bool = false,
    text_overflow: TextOverflow = .clip,
    text_shadow: ?ShadowSpec = null,
    shader_effect_id: u32 = 0,
    material_id: u64 = 0,
    material_params: [4]f32 = .{ 0, 0, 0, 0 },
    material_tint: graphics.Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
    is_portal: bool = false,
    layout_mode: LayoutMode = .flex,
    grid: GridSpec = .{},
    radial: RadialSpec = .{},
    col_span: u16 = 1,
    row_span: u16 = 1,
    anchor: Anchor = .none,
    nine_slice: ?NineSlice = null,
    texture_region: ?TextureRegion = null,

    /// True for a node that its parent leaves out of the flow.
    fn outOfFlow(self: UiStyle) bool {
        return self.position != .relative;
    }

    /// True for a node painted and hit after its layer, outside the clip of its parent.
    fn escapesParent(self: UiStyle) bool {
        return self.is_portal or self.position == .fixed;
    }

    /// Resolves effective padding edges (falling back to uniform `padding`).
    pub fn resolvedPadding(self: UiStyle) Edges {
        return self.padding_edges orelse Edges.all(self.padding);
    }
};

/// Axis-aligned rectangle in logical UI coordinates.
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,

    /// Returns true if `(px, py)` lies within this rectangle.
    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px <= self.x + self.width and
            py >= self.y and py <= self.y + self.height;
    }
};

/// Alias for `Rect` used by layout/paint hook signatures.
pub const UiRect = Rect;

/// Inherited paint state propagated down `UiTree.paintNode`.
pub const UiPaintContext = struct {
    transform: UiTransform2D = .{},
    opacity: f32 = 1.0,
    clip: ?graphics.ClipRect = null,
};

/// Custom per-node vector/canvas draw callback invoked during `UiTree.paint`.
pub const CustomRenderFn = *const fn (
    ctx: ?*anyopaque,
    rect: Rect,
    out_cmds: *std.ArrayList(graphics.DrawCommand),
    allocator: std.mem.Allocator,
) anyerror!void;

fn inlineIcon(name: []const u8) graphics.IconKind {
    inline for (.{ graphics.IconKind.settings, .search, .check, .plus }) |kind| {
        if (std.mem.eql(u8, name, @tagName(kind))) return kind;
    }
    return .info;
}

/// Positions the spans of a `rich_text` node. Lines break at `\n`, and between words when the node wraps its text. Each
/// line is as high as its highest item, and the items are centered on it. Positions are window pixels from the start of the text, before the DPI scale.
const RichTextFlow = struct {
    tree: *const UiTree,
    node: usize,
    font_id: u64,
    scale: f32,
    /// Window pixels per UI unit.
    unit: f32,
    text_height: f32,
    /// Widest line in window pixels. Infinite when the node does not wrap.
    limit: f32,
    x: f32 = 0,
    y: f32 = 0,
    line_height: f32 = 0,
    /// Next content of the current line.
    place: Place,
    line: Line = .{},

    const Item = struct { span: rich_text.RichTextSpan, x: f32, y: f32, width: f32, height: f32 };

    /// Position in the text: a span that is already read in part, then the rest.
    const Place = struct {
        spans: rich_text.Iterator,
        rest: ?rich_text.RichTextSpan = null,

        fn next(self: *Place) ?rich_text.RichTextSpan {
            const rest = self.rest orelse return self.spans.next();
            self.rest = null;
            return rest;
        }

        /// Place in text span `span`, `at` bytes from its start. The rest of the text follows `self`.
        fn inside(self: Place, span: rich_text.RichTextSpan, at: usize) Place {
            var out = self;
            out.rest = span;
            out.rest.?.text.slice = span.text.slice[at..];
            return out;
        }
    };

    /// What a line holds: whole spans, then the first bytes of the span after them.
    const Line = struct {
        spans: usize = 0,
        cut: usize = 0,
        /// Start of the next line, or null for the last one.
        after: ?Place = null,
    };

    /// `width` is the inner width of the node in UI units. Only a node that wraps uses it.
    fn init(tree: *const UiTree, idx: usize, width: f32) RichTextFlow {
        const node = &tree.nodes.items[idx];
        const scale = tree.resolveFontScale(node.style);
        const wraps = node.style.text_overflow == .wrap and width > 0;
        var self: RichTextFlow = .{
            .tree = tree,
            .node = idx,
            .font_id = tree.resolveFontId(node.style),
            .scale = scale,
            .unit = tree.uiUnit(),
            .text_height = 8.0 * scale,
            // A node as wide as its text must not wrap because of rounding.
            .limit = if (wraps) width * tree.uiUnit() + 0.01 else std.math.inf(f32),
            .place = .{ .spans = .{ .input = node.text } },
        };
        self.startLine();
        return self;
    }

    /// Size of the whole text in UI units. See `init` for `width`.
    fn measure(tree: *const UiTree, idx: usize, width: f32) [2]f32 {
        var self = init(tree, idx, width);
        var widest: f32 = 0;
        while (self.next()) |item| widest = @max(widest, item.x + item.width);
        return .{ widest / self.unit, (self.y + self.line_height) / self.unit };
    }

    fn next(self: *RichTextFlow) ?Item {
        while (true) {
            if (self.line.spans > 0) {
                self.line.spans -= 1;
                return self.put(self.place.next().?);
            }
            if (self.line.cut > 0) {
                var span = self.place.next().?;
                span.text.slice = span.text.slice[0..self.line.cut];
                self.line.cut = 0;
                return self.put(span);
            }
            self.place = self.line.after orelse return null;
            self.x = 0;
            self.y += self.line_height + self.text_height * 0.25;
            self.startLine();
        }
    }

    fn put(self: *RichTextFlow, span: rich_text.RichTextSpan) Item {
        const height = self.heightOf(span);
        const item: Item = .{ .span = span, .x = self.x, .y = self.y + (self.line_height - height) * 0.5, .width = self.widthOf(span), .height = height };
        self.x += item.width;
        return item;
    }

    fn startLine(self: *RichTextFlow) void {
        self.line = self.planLine();
        self.line_height = self.text_height;
        var ahead = self.place;
        for (0..self.line.spans) |_| self.line_height = @max(self.line_height, self.heightOf(ahead.next().?));
    }

    /// Finds where the line that starts at `place` ends. A line breaks at a space, or next to an icon, image or node.
    /// A word that is wider than a whole line is cut. Spans of different color can share a word.
    fn planLine(self: *const RichTextFlow) Line {
        var at = self.place;
        var count: usize = 0;
        var x: f32 = 0;
        var best: ?Line = null;
        while (true) {
            const before = at;
            const span = at.next() orelse return .{ .spans = count };
            if (span == .line_break) return .{ .spans = count, .after = at };
            if (self.limit == std.math.inf(f32)) {
                count += 1;
                continue;
            }
            const width = self.widthOf(span);
            if (span != .text) {
                if (x + width > self.limit and count > 0) return .{ .spans = count, .after = before };
                x += width;
                count += 1;
                best = .{ .spans = count, .after = at };
                continue;
            }
            const text = span.text.slice;
            const fits = x + width <= self.limit;
            var i: usize = 0;
            while (i < text.len) {
                const end = @min(i + (std.unicode.utf8ByteSequenceLength(text[i]) catch 1), text.len);
                const space = text[i] == ' ' or text[i] == '\t';
                // The space itself may pass the end of the line.
                if (space) best = .{ .spans = count, .cut = i, .after = at.inside(span, end) };
                if (!space and !fits and x + self.textWidth(text[0..end]) > self.limit) {
                    if (best) |line| return self.trimEnd(line);
                    // Each line takes at least one character.
                    const cut = if (i == 0 and count == 0) end else i;
                    return self.trimEnd(.{ .spans = count, .cut = cut, .after = at.inside(span, cut) });
                }
                i = end;
            }
            x += width;
            count += 1;
        }
    }

    /// Drops the next line when nothing is left for it, and takes a `\n` that follows directly.
    fn trimEnd(_: *const RichTextFlow, line: Line) Line {
        var out = line;
        var ahead = line.after.?;
        while (true) {
            const before = ahead;
            const span = ahead.next() orelse {
                out.after = null;
                return out;
            };
            if (span == .text and span.text.slice.len == 0) continue;
            out.after = if (span == .line_break) ahead else before;
            return out;
        }
    }

    fn textWidth(self: *const RichTextFlow, text: []const u8) f32 {
        return self.tree.measureTextWidthForFont(self.font_id, text, self.scale);
    }

    /// Child node that `span` names, when it is one.
    fn child(self: *const RichTextFlow, span: rich_text.RichTextSpan) ?usize {
        if (span != .node) return null;
        const idx = self.tree.findById(span.node) orelse return null;
        const node = &self.tree.nodes.items[idx];
        return if (node.parent == self.node and node.style.position == .in_text and node.style.visible) idx else null;
    }

    fn widthOf(self: *const RichTextFlow, span: rich_text.RichTextSpan) f32 {
        return switch (span) {
            .text => |t| self.textWidth(t.slice),
            .icon => self.text_height,
            .image => |image| if (image.size) |size| size[0] * self.unit else self.text_height,
            .node => width: {
                const idx = self.child(span) orelse break :width 0;
                const node = &self.tree.nodes.items[idx];
                // A row asks for the width before the child has a layout.
                const known = self.tree.resolveWidthSpec(node.style) == .px or node.kind == .label or node.kind == .button;
                break :width (if (known) self.tree.estimateIntrinsicWidth(idx, std.math.inf(f32)) else node.layout.width) * self.unit;
            },
            .line_break => 0,
        };
    }

    /// Link id under a point in the same window-pixel space as `Item`. Spaces at either end of a
    /// link piece are outside the hit region. A link that wraps yields one region per line.
    fn linkAt(self: *RichTextFlow, x: f32, y: f32) ?[]const u8 {
        while (self.next()) |item| {
            if (item.span != .text) continue;
            const link = item.span.text.link orelse continue;
            const slice = item.span.text.slice;
            var lead: usize = 0;
            while (lead < slice.len and slice[lead] == ' ') lead += 1;
            var trail: usize = slice.len;
            while (trail > lead and slice[trail - 1] == ' ') trail -= 1;
            if (trail == lead) continue;
            const lead_w = self.textWidth(slice[0..lead]);
            const hit_w = self.textWidth(slice[lead..trail]);
            if (x >= item.x + lead_w and x < item.x + lead_w + hit_w and y >= item.y and y < item.y + item.height) return link;
        }
        return null;
    }

    fn heightOf(self: *const RichTextFlow, span: rich_text.RichTextSpan) f32 {
        return switch (span) {
            .image => |image| if (image.size) |size| size[1] * self.unit else self.text_height,
            .node => if (self.child(span)) |idx| self.tree.nodes.items[idx].layout.height * self.unit else 0,
            else => self.text_height,
        };
    }
};

/// Descriptor passed to `UiTree.createNode`.
pub const UiNodeDescriptor = struct {
    id: []const u8,
    kind: NodeKind,
    text: []const u8 = "",
    /// Explicit accessible name copied onto the node. Empty leaves the snapshot on visible text.
    accessible_name: []const u8 = "",
    placeholder: []const u8 = "",
    action: []const u8 = "",
    style: UiStyle = .{},
    focusable: bool = false,
    disabled: bool = false,
    scrollable: bool = false,
    pickable: bool = true,
    cursor: CursorHint = .default,
    tab_index: i32 = 0,
    user_tag: u64 = 0,
    paint_extra: PaintExtra = .none,
    rich_text: bool = false,
    mask_char: ?u8 = null,
    on_render: ?CustomRenderFn = null,
    on_render_ctx: ?*anyopaque = null,
    /// See `UiNode.surface`.
    surface: u8 = 0,
};

/// Semantic accessibility role of a UI node.
pub const SemanticRole = enum {
    /// Derived from the node's kind.
    none,
    panel,
    label,
    button,
    textbox,
    list,
    custom,
    list_item,
    checkbox,
    radio,
    switch_control,
    slider,
    spinbutton,
    scrollbar,
    menu,
    menu_item,
    tab_list,
    tab,
    dialog,
    tooltip,
    tree,
    tree_item,
    table,
    row,
    cell,
    progress_bar,
    combobox,
};

/// Retained node stored inside `UiTree`.
pub const UiNode = struct {
    id: []const u8,
    kind: NodeKind,
    text: []const u8,
    /// Explicit accessible name. Empty means the snapshot uses `text`, then `id`.
    accessible_name: []const u8 = "",
    placeholder: []const u8 = "",
    action: []const u8,
    style: UiStyle,
    layout: Rect,
    children: std.ArrayList(usize),
    parent: ?usize = null,
    generation: u32 = 1,
    alive: bool = true,
    focused: bool = false,
    focus_visible: bool = false,
    hovered: bool = false,
    pressed: bool = false,
    disabled: bool = false,
    checked: bool = false,
    selected: bool = false,
    rich_text: bool = false,
    mask_char: ?u8 = null,
    on_render: ?CustomRenderFn = null,
    on_render_ctx: ?*anyopaque = null,
    expanded: bool = false,
    focusable: bool = false,
    scrollable: bool = false,
    pickable: bool = true,
    cursor: CursorHint = .default,
    tab_index: i32 = 0,
    /// Logical owner of an out-of-layout root; see `UiTree.setOwner`.
    owner: ?UiNodeId = null,
    /// Widget-defined visual variant, interpreted by the styling library that created the node.
    variant: u8 = 0,
    /// Surface context published to descendants; `0` inherits from the parent.
    surface: u8 = 0,
    /// Accessibility role; widgets fill it, `.none` derives one from `kind`.
    role: SemanticRole = .none,
    user_tag: u64 = 0,
    paint_extra: PaintExtra = .none,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    content_width: f32 = 0,
    content_height: f32 = 0,
    /// Data that a styling library keeps for the node. The tree frees it with the node.
    skin: ?NodeSkin = null,
};

/// Styling data owned by a node. `destroy` identifies the library that attached it.
pub const NodeSkin = struct {
    ptr: *anyopaque,
    destroy: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,
};

/// Retained UI tree IR providing layout, hit testing, interaction state, and draw emission.
pub const UiTree = struct {
    allocator: std.mem.Allocator,
    /// Theme-wide focus ring colour that replaces each node's `focus_ring_color`.
    focus_ring_override: ?graphics.Color = null,
    nodes: std.ArrayList(UiNode),
    roots: std.ArrayList(usize),
    id_index: std.StringHashMapUnmanaged(usize),
    /// Indices of dead slots available for reuse. Their `generation` was already bumped, so
    /// handles to the previous occupant stay invalid.
    free_slots: std.ArrayList(usize) = .empty,
    focused_node: ?usize,
    hovered_node: ?usize = null,
    pressed_node: ?usize = null,
    pointer_capture_node: ?usize = null,
    last_modal_root: ?usize = null,
    modal_restore_focus: ?UiNodeId = null,
    focus_visible: bool = false,
    caret_phase: f32 = 0.0,
    /// Duration of the current frame in seconds; advances caret blinking (set by the widget runtime).
    frame_dt_s: f32 = 1.0 / 60.0,
    text_cursor: usize = 0,
    /// Other end of the focused textbox selection, or `null` when nothing is selected.
    selection_anchor: ?usize = null,
    /// Active uncommitted IME composition rendered inline on the focused `.textbox`.
    preedit: TextPreedit = .{},
    measure_text_fn: ?TextMeasureFn = null,
    measure_text_with_font_fn: ?TextMeasureFontFn = null,
    measure_text_ctx: ?*anyopaque = null,
    font_registry: ?*const fonts.FontRegistry = null,
    dirty: DirtyFlags = .{},
    dpi_scale: f32 = 1.0,
    /// Global UI scale multiplier applied on top of `dpi_scale`.
    ui_scale: f32 = 1.0,
    /// Font size in logical pixels that one `rem` measures. Change it with `setRootFontSize`.
    root_font_px: f32 = 16.0,
    /// Size of the box that holds `.fixed` nodes and roots, in UI units. Set by `layoutTree`.
    layout_viewport: [2]f32 = .{ 1280.0, 720.0 },
    viewport_width: f32 = 1280.0,
    viewport_height: f32 = 720.0,
    /// Opaque user context passed to optional tree lifecycle/layout/paint hooks.
    hook_ctx: ?*anyopaque = null,
    /// Optional custom intrinsic measurement hook for `.auto`-sized nodes.
    measure_hook: ?*const fn (ctx: ?*anyopaque, tree: *const UiTree, node_id: UiNodeId, avail_w: f32, avail_h: f32) ?behavior.MeasureResult = null,
    /// Optional post-layout hook invoked after a node's `layout` rect is finalized.
    arrange_hook: ?*const fn (ctx: ?*anyopaque, tree: *UiTree, node_id: UiNodeId, rect: UiRect) void = null,
    /// Optional custom paint hook; returning `true` skips default node chrome.
    paint_hook: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, tree: *const UiTree, node_id: UiNodeId, rect: UiRect, out_cmds: *std.ArrayList(graphics.DrawCommand)) anyerror!bool = null,
    /// Optional destruction hook invoked for each node before `alive` becomes `false`.
    destroy_hook: ?*const fn (ctx: ?*anyopaque, node_id: UiNodeId) void = null,

    /// Uncommitted IME preedit composition state painted inline for the focused `.textbox`.
    /// Never modifies `UiNode.text`; cleared automatically on focus change, removal, commit, or `clear()`.
    pub const TextPreedit = struct {
        /// Bounded UTF-8 preedit buffer (matches `window.InputService.text_editing`).
        buf: [64]u8 = @splat(0),
        /// Active byte length inside `buf`.
        len: usize = 0,
        /// Platform-supplied code point start index inside `buf[0..len]`, or `-1` when unspecified.
        selection_start: i32 = -1,
        /// Platform-supplied code point selection length inside `buf[0..len]`, or `-1` when unspecified.
        selection_len: i32 = -1,

        /// Returns the active UTF-8 preedit slice.
        pub fn slice(self: *const TextPreedit) []const u8 {
            return self.buf[0..self.len];
        }
    };

    /// Optional backend text width callback (`content`, `font_scale`) -> logical width in pixels.
    pub const TextMeasureFn = *const fn (ctx: ?*anyopaque, content: []const u8, scale: f32) f32;
    /// Optional font-aware backend text width callback (`font_id`, `content`, `font_scale`) -> logical width in pixels.
    pub const TextMeasureFontFn = *const fn (ctx: ?*anyopaque, font_id: u64, content: []const u8, scale: f32) f32;

    /// Marks layout (and downstream paint/input) dirty.
    pub fn markLayoutDirty(self: *UiTree) void {
        self.dirty.layout = true;
        self.dirty.paint = true;
        self.dirty.input = true;
    }

    /// Marks only visual paint commands dirty without invalidating layout or focus.
    pub fn markPaintDirty(self: *UiTree) void {
        self.dirty.paint = true;
    }

    /// Marks hit-test/input state dirty.
    pub fn markInputDirty(self: *UiTree) void {
        self.dirty.input = true;
    }

    /// Clears all dirty flags after a frame pass completes.
    pub fn clearDirtyFlags(self: *UiTree) void {
        self.dirty = .{ .layout = false, .paint = false, .input = false };
    }

    /// Updates viewport dimensions and `dpi_scale`, marking layout dirty only if changed.
    pub fn setViewport(self: *UiTree, width: f32, height: f32, dpi: f32) void {
        const s_dpi = if (dpi > 0.0 and std.math.isFinite(dpi)) dpi else 1.0;
        if (self.viewport_width == width and self.viewport_height == height and self.dpi_scale == s_dpi) return;
        self.viewport_width = width;
        self.viewport_height = height;
        self.dpi_scale = s_dpi;
        self.markLayoutDirty();
    }

    /// Updates the global UI scale multiplier (`ui_scale`), marking layout dirty only if changed.
    pub fn setScale(self: *UiTree, scale: f32) void {
        const s = if (scale > 0.0 and std.math.isFinite(scale)) scale else 1.0;
        if (self.ui_scale == s) return;
        self.ui_scale = s;
        self.markLayoutDirty();
    }

    /// Converts screen/viewport coordinates into unscaled UI layout coordinates.
    pub fn screenToUi(self: *const UiTree, sx: f32, sy: f32) struct { x: f32, y: f32 } {
        if (self.ui_scale == 1.0 or self.ui_scale <= 0.0) return .{ .x = sx, .y = sy };
        return .{ .x = sx / self.ui_scale, .y = sy / self.ui_scale };
    }

    /// Computes the accumulated affine 2D transform (in unscaled UI layout coordinates) for `idx`
    /// by composing its ancestors' transforms from root down to `idx` around each node's center.
    pub fn computeAccumulatedTransform(self: *const UiTree, idx: usize) UiTransform2D {
        var acc = UiTransform2D{};
        var cur: ?usize = idx;
        while (cur) |c_idx| {
            if (c_idx >= self.nodes.items.len) break;
            const node = &self.nodes.items[c_idx];
            if (!node.alive) break;
            const tr = node.style.transform;
            const cx = node.layout.x + node.layout.width * 0.5;
            const cy = node.layout.y + node.layout.height * 0.5;
            const lx = cx * (1.0 - tr.scale_x) + tr.translate_x;
            const ly = cy * (1.0 - tr.scale_y) + tr.translate_y;
            acc = .{
                .translate_x = acc.translate_x * tr.scale_x + lx,
                .translate_y = acc.translate_y * tr.scale_y + ly,
                .scale_x = acc.scale_x * tr.scale_x,
                .scale_y = acc.scale_y * tr.scale_y,
            };
            if (node.style.position == .fixed) break;
            cur = node.parent;
        }
        return acc;
    }

    /// Converts screen/viewport coordinates into local coordinates relative to `idx`'s layout origin,
    /// inverting both `ui_scale` and the accumulated ancestor and node transforms.
    pub fn screenToLocal(self: *const UiTree, idx: usize, sx: f32, sy: f32) struct { x: f32, y: f32 } {
        const pt = self.screenToUi(sx, sy);
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return .{ .x = pt.x, .y = pt.y };
        const acc = self.computeAccumulatedTransform(idx);
        const inv_sx = if (@abs(acc.scale_x) > 1e-5) acc.scale_x else 1.0;
        const inv_sy = if (@abs(acc.scale_y) > 1e-5) acc.scale_y else 1.0;
        const layout = self.nodes.items[idx].layout;
        return .{
            .x = (pt.x - acc.translate_x) / inv_sx - layout.x,
            .y = (pt.y - acc.translate_y) / inv_sy - layout.y,
        };
    }

    /// Updates `node`'s text in place while preserving focus and scroll offsets.
    /// Marks layout dirty only when text content actually changed.
    pub fn setText(self: *UiTree, idx: usize, new_text: []const u8) !void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        const node = &self.nodes.items[idx];
        if (std.mem.eql(u8, node.text, new_text)) return;
        const copy = try self.allocator.dupe(u8, new_text);
        self.allocator.free(node.text);
        node.text = copy;
        self.markLayoutDirty();
    }

    /// Updates `node`'s visibility, marking layout dirty only if changed.
    pub fn setVisibility(self: *UiTree, idx: usize, visible: bool) void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        if (self.nodes.items[idx].style.visible == visible) return;
        self.nodes.items[idx].style.visible = visible;
        self.markLayoutDirty();
    }

    /// Updates `node`'s enabled state, marking paint and input dirty only if changed.
    pub fn setEnabled(self: *UiTree, idx: usize, enabled: bool) void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        const disabled = !enabled;
        if (self.nodes.items[idx].disabled == disabled) return;
        self.nodes.items[idx].disabled = disabled;
        self.markPaintDirty();
        self.markInputDirty();
    }

    /// Updates `node`'s scroll offsets, marking layout dirty only if changed.
    pub fn setScroll(self: *UiTree, idx: usize, sx: f32, sy: f32) void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        if (self.nodes.items[idx].scroll_x == sx and self.nodes.items[idx].scroll_y == sy) return;
        self.nodes.items[idx].scroll_x = sx;
        self.nodes.items[idx].scroll_y = sy;
        self.markLayoutDirty();
    }

    /// Updates `node`'s local 2D transform, marking paint and input dirty.
    pub fn setTransform(self: *UiTree, idx: usize, transform: UiTransform2D) void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        self.nodes.items[idx].style.transform = transform;
        self.markPaintDirty();
        self.markInputDirty();
    }

    /// Runs `layoutTree` only if `dirty.layout` is set, then clears `dirty.layout`.
    pub fn layoutIfDirty(self: *UiTree, viewport_width: f32, viewport_height: f32) void {
        self.setViewport(viewport_width, viewport_height, self.dpi_scale);
        if (!self.dirty.layout) return;
        self.layoutTree(viewport_width, viewport_height);
        self.dirty.layout = false;
    }

    /// Wraps UTF-8 `text` into lines fitting within `max_width` using `measureTextWidth`.
    /// Tolerates malformed/invalid UTF-8 sequences without failing or splitting codepoints.
    pub fn wrapText(
        self: *const UiTree,
        allocator: std.mem.Allocator,
        text: []const u8,
        max_width: f32,
        scale: f32,
        out_lines: *std.ArrayList([]const u8),
    ) !void {
        return self.wrapTextForFont(0, allocator, text, max_width, scale, out_lines);
    }

    /// Wraps UTF-8 `text` into lines fitting within `max_width` using the resolved font for `node_style`.
    pub fn wrapTextForNode(
        self: *const UiTree,
        node_style: UiStyle,
        allocator: std.mem.Allocator,
        text: []const u8,
        max_width: f32,
        scale: f32,
        out_lines: *std.ArrayList([]const u8),
    ) !void {
        return self.wrapTextForFont(self.resolveFontId(node_style), allocator, text, max_width, scale, out_lines);
    }

    /// Wraps UTF-8 `text` into lines fitting within `max_width` using `measureTextWidthForFont`.
    pub fn wrapTextForFont(
        self: *const UiTree,
        font_id: u64,
        allocator: std.mem.Allocator,
        text: []const u8,
        max_width: f32,
        scale: f32,
        out_lines: *std.ArrayList([]const u8),
    ) !void {
        var line_iter = std.mem.splitScalar(u8, text, '\n');
        while (line_iter.next()) |para| {
            if (para.len == 0) {
                try out_lines.append(allocator, "");
                continue;
            }
            if (max_width <= 0.0 or self.measureTextWidthForFont(font_id, para, scale) <= max_width) {
                try out_lines.append(allocator, para);
                continue;
            }
            var start: usize = 0;
            var last_space: ?usize = null;
            var i: usize = 0;
            while (i < para.len) {
                const seq_len = std.unicode.utf8ByteSequenceLength(para[i]) catch 1;
                const step = @min(seq_len, para.len - i);
                if (para[i] == ' ' or para[i] == '\t') {
                    last_space = i;
                }
                const next_i = i + step;
                if (next_i > start and self.measureTextWidthForFont(font_id, para[start..next_i], scale) > max_width) {
                    if (last_space) |sp| {
                        if (sp > start) {
                            try out_lines.append(allocator, para[start..sp]);
                            start = sp + 1;
                            last_space = null;
                            i = start;
                            continue;
                        }
                    }
                    const break_at = if (i > start) i else next_i;
                    try out_lines.append(allocator, para[start..break_at]);
                    start = break_at;
                    last_space = null;
                    i = start;
                    continue;
                }
                i = next_i;
            }
            if (start < para.len) {
                try out_lines.append(allocator, para[start..]);
            }
        }
    }

    /// Attaches or detaches a `FontRegistry` used to resolve `font_handle` / `font_id` and `font_size_px`.
    pub fn setFontRegistry(self: *UiTree, reg: ?*const fonts.FontRegistry) void {
        if (self.font_registry == reg) return;
        self.font_registry = reg;
        self.markLayoutDirty();
    }

    /// Changes the size that `rem` units are relative to and lays the tree out again.
    pub fn setRootFontSize(self: *UiTree, px: f32) void {
        if (px <= 0 or self.root_font_px == px) return;
        self.root_font_px = px;
        self.markLayoutDirty();
    }

    fn resolveUnscaledFontScale(self: *const UiTree, style: UiStyle) f32 {
        const size_px: ?f32 = if (style.font_size_rem) |rem| rem * self.root_font_px else style.font_size_px;
        if (size_px) |px| if (px > 0.0) return self.fontScaleForPx(style, px);
        return if (style.font_scale > 0.0) style.font_scale else 1.0;
    }

    /// Scale that draws the font of `style` at `px`.
    fn fontScaleForPx(self: *const UiTree, style: UiStyle, px: f32) f32 {
        if (self.font_registry) |reg| {
            if (style.font_handle) |fh| return reg.scaleFor(fh, px);
            if (style.font_id != 0) return reg.scaleForFontId(style.font_id, px);
        }
        return px / 16.0;
    }

    fn resolveFontId(self: *const UiTree, style: UiStyle) u64 {
        if (style.font_handle) |fh| {
            if (self.font_registry) |reg| return reg.fontIdFor(fh);
        }
        return style.font_id;
    }

    /// Resolves the effective text scale factor for `style` using `font_size_px`, `font_registry`, and `ui_scale`.
    pub fn resolveFontScale(self: *const UiTree, style: UiStyle) f32 {
        const base = self.resolveUnscaledFontScale(style);
        return if (self.ui_scale != 1.0 and self.ui_scale > 0.0) base * self.ui_scale else base;
    }

    fn measureTextWidth(self: *const UiTree, txt: []const u8, scale: f32) f32 {
        if (self.measure_text_fn) |f| {
            return f(self.measure_text_ctx, txt, scale);
        }
        if (self.measure_text_with_font_fn) |f| {
            return f(self.measure_text_ctx, 0, txt, scale);
        }
        return measureTextSimple(txt, scale).width;
    }

    fn measureTextWidthForFont(self: *const UiTree, font_id: u64, txt: []const u8, scale: f32) f32 {
        if (self.measure_text_with_font_fn) |f| {
            return f(self.measure_text_ctx, font_id, txt, scale);
        }
        return self.measureTextWidth(txt, scale);
    }

    /// Initializes an empty `UiTree`.
    pub fn init(allocator: std.mem.Allocator) UiTree {
        return .{
            .allocator = allocator,
            .nodes = .empty,
            .roots = .empty,
            .id_index = .empty,
            .focused_node = null,
        };
    }

    /// Releases all node buffers and indices owned by `UiTree`.
    pub fn deinit(self: *UiTree) void {
        self.id_index.deinit(self.allocator);
        for (self.nodes.items) |*node| {
            if (node.alive) {
                self.allocator.free(node.id);
                self.allocator.free(node.text);
                self.allocator.free(node.accessible_name);
                self.allocator.free(node.action);
                if (node.skin) |skin| skin.destroy(skin.ptr, self.allocator);
            }
            node.children.deinit(self.allocator);
        }
        self.nodes.deinit(self.allocator);
        self.roots.deinit(self.allocator);
        self.free_slots.deinit(self.allocator);
    }

    /// Destroys every node while retaining backing capacity. Slots are kept (dead, generation
    /// bumped) and reused by later `createNode` calls, so `UiNodeId`s from before the clear can
    /// never resolve to a node created after it.
    pub fn clear(self: *UiTree) void {
        self.id_index.clearRetainingCapacity();
        // Reserved by createNode (free_slots capacity >= nodes.len), so this cannot fail.
        self.free_slots.clearRetainingCapacity();
        var i = self.nodes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.nodes.items[i].alive) {
                if (self.destroy_hook) |dh| {
                    if (self.idOf(i)) |nid| {
                        dh(self.hook_ctx, nid);
                    }
                }
                self.killNode(&self.nodes.items[i]);
            }
            self.nodes.items[i].children.clearRetainingCapacity();
            self.nodes.items[i].parent = null;
            self.free_slots.appendAssumeCapacity(i); // reverse order: lowest index is reused first
        }
        self.roots.clearRetainingCapacity();
        self.focused_node = null;
        self.hovered_node = null;
        self.pressed_node = null;
        self.pointer_capture_node = null;
        self.last_modal_root = null;
        self.modal_restore_focus = null;
        self.focus_visible = false;
        self.text_cursor = 0;
        self.preedit = .{};
        self.markLayoutDirty();
    }

    /// Frees a node's owned strings and marks it dead with a fresh generation.
    fn killNode(self: *UiTree, node: *UiNode) void {
        self.allocator.free(node.id);
        self.allocator.free(node.text);
        self.allocator.free(node.accessible_name);
        self.allocator.free(node.action);
        node.id = &.{};
        node.text = &.{};
        node.accessible_name = &.{};
        node.action = &.{};
        if (node.skin) |skin| skin.destroy(skin.ptr, self.allocator);
        node.skin = null;
        node.alive = false;
        node.generation +%= 1;
        if (node.generation == 0) node.generation = 1; // 0 is reserved for "no handle"
    }

    /// Creates a node under `parent_idx` (or as a root when `null`) and returns its index.
    pub fn createNode(self: *UiTree, parent_idx: ?usize, desc: UiNodeDescriptor) !usize {
        const id_copy = try self.allocator.dupe(u8, desc.id);
        errdefer self.allocator.free(id_copy);
        const text_copy = try self.allocator.dupe(u8, desc.text);
        errdefer self.allocator.free(text_copy);
        const name_copy = try self.allocator.dupe(u8, desc.accessible_name);
        errdefer self.allocator.free(name_copy);
        const action_copy = try self.allocator.dupe(u8, desc.action);
        errdefer self.allocator.free(action_copy);

        if (parent_idx) |p| {
            if (p >= self.nodes.items.len or !self.nodes.items[p].alive) return error.InvalidParentNode;
            try self.nodes.items[p].children.ensureUnusedCapacity(self.allocator, 1);
        } else {
            try self.roots.ensureUnusedCapacity(self.allocator, 1);
        }
        // Keep free_slots able to hold every slot so destroying nodes never allocates.
        try self.free_slots.ensureTotalCapacity(self.allocator, self.nodes.items.len + 1);
        if (self.free_slots.items.len == 0) try self.nodes.ensureUnusedCapacity(self.allocator, 1);
        if (id_copy.len > 0) {
            try self.id_index.ensureUnusedCapacity(self.allocator, 1);
        }

        const reused = self.free_slots.pop();
        const idx = reused orelse self.nodes.items.len;
        const auto_focusable = desc.focusable or desc.kind == .button or desc.kind == .textbox;
        const prior_generation: u32 = if (reused) |r| self.nodes.items[r].generation else 1;
        const prior_children: std.ArrayList(usize) = if (reused) |r| self.nodes.items[r].children else .empty;
        const fresh: UiNode = .{
            .id = id_copy,
            .kind = desc.kind,
            .text = text_copy,
            .accessible_name = name_copy,
            .placeholder = desc.placeholder,
            .action = action_copy,
            .style = desc.style,
            .layout = .{},
            .children = prior_children, // keeps the dead slot's capacity instead of leaking it
            .parent = parent_idx,
            .generation = prior_generation,
            .alive = true,
            .focused = false,
            .disabled = desc.disabled,
            .focusable = auto_focusable,
            .scrollable = desc.scrollable or desc.kind == .virtual_list,
            .pickable = desc.pickable,
            .cursor = desc.cursor,
            .tab_index = desc.tab_index,
            .user_tag = desc.user_tag,
            .surface = desc.surface,
            .paint_extra = desc.paint_extra,
            .rich_text = desc.rich_text,
            .mask_char = desc.mask_char,
            .on_render = desc.on_render,
            .on_render_ctx = desc.on_render_ctx,
        };
        if (reused != null) self.nodes.items[idx] = fresh else self.nodes.appendAssumeCapacity(fresh);

        if (parent_idx) |p| {
            self.nodes.items[p].children.appendAssumeCapacity(idx);
        } else {
            self.roots.appendAssumeCapacity(idx);
        }
        if (id_copy.len > 0) {
            self.id_index.putAssumeCapacity(id_copy, idx);
        }
        self.markLayoutDirty();
        return idx;
    }

    /// Returns a generational `UiNodeId` for `idx`, or `null` if invalid/dead.
    pub fn idOf(self: *const UiTree, idx: usize) ?UiNodeId {
        if (idx >= self.nodes.items.len) return null;
        const n = &self.nodes.items[idx];
        if (!n.alive) return null;
        return .{ .index = @intCast(idx), .generation = n.generation };
    }

    /// Resolves a generational `UiNodeId` to its current slice index if alive.
    pub fn resolveId(self: *const UiTree, id: UiNodeId) ?usize {
        if (id.index >= self.nodes.items.len) return null;
        const n = &self.nodes.items[id.index];
        if (!n.alive or n.generation != id.generation) return null;
        return id.index;
    }

    /// Detaches and frees a node and all of its descendants.
    pub fn removeSubtree(self: *UiTree, idx: usize) void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        if (self.nodes.items[idx].parent) |p_idx| {
            if (p_idx < self.nodes.items.len and self.nodes.items[p_idx].alive) {
                var children = &self.nodes.items[p_idx].children;
                for (children.items, 0..) |c, ci| {
                    if (c == idx) {
                        _ = children.orderedRemove(ci);
                        break;
                    }
                }
            }
        } else {
            for (self.roots.items, 0..) |r, ri| {
                if (r == idx) {
                    _ = self.roots.orderedRemove(ri);
                    break;
                }
            }
        }
        self.destroySubtreeRecursive(idx);
        self.sweepOrphanedRoots();
        self.markLayoutDirty();
    }

    /// Moves `idx` under `new_parent` (or to the root list when `null`), rejecting cycles.
    pub fn reparent(self: *UiTree, idx: usize, new_parent: ?usize) !void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return error.InvalidNode;
        if (new_parent) |p| {
            if (p >= self.nodes.items.len or !self.nodes.items[p].alive) return error.InvalidParentNode;
            if (p == idx or self.isInSubtree(p, idx)) return error.CyclicHierarchy;
        }
        const old_parent = self.nodes.items[idx].parent;
        if (old_parent == new_parent) return;

        if (new_parent) |p| {
            try self.nodes.items[p].children.ensureUnusedCapacity(self.allocator, 1);
        } else {
            try self.roots.ensureUnusedCapacity(self.allocator, 1);
        }

        if (old_parent) |p_idx| {
            if (p_idx < self.nodes.items.len and self.nodes.items[p_idx].alive) {
                var children = &self.nodes.items[p_idx].children;
                for (children.items, 0..) |c, ci| {
                    if (c == idx) {
                        _ = children.orderedRemove(ci);
                        break;
                    }
                }
            }
        } else {
            for (self.roots.items, 0..) |r, ri| {
                if (r == idx) {
                    _ = self.roots.orderedRemove(ri);
                    break;
                }
            }
        }

        if (new_parent) |p| {
            self.nodes.items[p].children.appendAssumeCapacity(idx);
        } else {
            self.roots.appendAssumeCapacity(idx);
        }
        self.nodes.items[idx].parent = new_parent;
        self.markLayoutDirty();
    }

    fn destroySubtreeRecursive(self: *UiTree, idx: usize) void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        // Pop children from back to front so reentrant destroy_hooks cannot dangle slices or pointers.
        while (self.nodes.items[idx].children.items.len > 0) {
            const c_idx = self.nodes.items[idx].children.pop().?;
            self.destroySubtreeRecursive(c_idx);
        }

        if (self.nodes.items[idx].id.len > 0) {
            _ = self.id_index.remove(self.nodes.items[idx].id);
        }
        if (self.focused_node == idx) {
            self.focused_node = null;
            self.preedit = .{};
        }
        if (self.hovered_node == idx) self.hovered_node = null;
        if (self.pressed_node == idx) self.pressed_node = null;
        if (self.pointer_capture_node == idx) self.pointer_capture_node = null;
        if (self.last_modal_root == idx) self.last_modal_root = null;

        const nid = self.idOf(idx);
        if (self.destroy_hook) |dh| {
            if (nid) |id_val| {
                dh(self.hook_ctx, id_val);
            }
        }
        if (idx < self.nodes.items.len and self.nodes.items[idx].alive) {
            self.killNode(&self.nodes.items[idx]);
            self.nodes.items[idx].parent = null;
            self.free_slots.appendAssumeCapacity(idx);
        }
    }

    /// Removes all children of `parent_idx` while keeping the parent node intact.
    pub fn clearChildren(self: *UiTree, parent_idx: usize) void {
        if (parent_idx >= self.nodes.items.len or !self.nodes.items[parent_idx].alive) return;
        while (self.nodes.items[parent_idx].children.items.len > 0) {
            const c_idx = self.nodes.items[parent_idx].children.pop().?;
            self.destroySubtreeRecursive(c_idx);
        }
        self.sweepOrphanedRoots();
        self.markLayoutDirty();
    }

    /// Looks up a node index by string ID.
    pub fn findById(self: *const UiTree, id: []const u8) ?usize {
        const idx = self.id_index.get(id) orelse return null;
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return null;
        return idx;
    }

    /// Returns the number of alive nodes in `UiTree`.
    pub fn nodeCount(self: *const UiTree) usize {
        var alive_count: usize = 0;
        for (self.nodes.items) |n| {
            if (n.alive) alive_count += 1;
        }
        return alive_count;
    }

    /// Font size of `style` in logical pixels, before `ui_scale`. It is what one `em` measures.
    pub fn fontSizePx(self: *const UiTree, style: UiStyle) f32 {
        return self.resolveUnscaledFontScale(style) / self.fontScaleForPx(style, 1.0);
    }

    fn resolveSize(self: *const UiTree, style: UiStyle, spec: SizeSpec) ResolvedSize {
        return switch (spec) {
            .auto => .auto,
            .px => |v| .{ .px = v },
            .percent => |v| .{ .percent = v },
            .grow => |v| .{ .grow = v },
            .em => |v| .{ .px = v * self.fontSizePx(style) },
            .rem => |v| .{ .px = v * self.root_font_px },
        };
    }

    fn resolveWidthSpec(self: *const UiTree, style: UiStyle) ResolvedSize {
        if (style.width_spec) |ws| return self.resolveSize(style, ws);
        if (style.width) |w| return .{ .px = w };
        return .auto;
    }

    fn resolveHeightSpec(self: *const UiTree, style: UiStyle) ResolvedSize {
        if (style.height_spec) |hs| return self.resolveSize(style, hs);
        if (style.height) |h| return .{ .px = h };
        return .auto;
    }

    /// Measures and lays out all visible root trees inside `(viewport_width, viewport_height)`.
    pub fn layoutTree(self: *UiTree, viewport_width: f32, viewport_height: f32) void {
        const ui_s: f32 = if (self.ui_scale > 0.0) self.ui_scale else 1.0;
        const vw = viewport_width / ui_s;
        const vh = viewport_height / ui_s;
        self.layout_viewport = .{ vw, vh };
        var y_cursor: f32 = 0;
        for (self.roots.items) |root_idx| {
            const root = &self.nodes.items[root_idx];
            if (!root.alive or !root.style.visible) continue;
            if (root.style.outOfFlow() or root.style.layer != .base) {
                self.layoutAbsoluteRoot(root_idx, vw, vh);
            } else {
                self.layoutNode(root_idx, 0, y_cursor, vw, vh);
                y_cursor += self.nodes.items[root_idx].layout.height;
            }
        }
    }

    fn layoutAbsoluteRoot(self: *UiTree, idx: usize, vw: f32, vh: f32) void {
        const style = self.nodes.items[idx].style;
        const w = switch (self.resolveWidthSpec(style)) {
            .px => |px_w| px_w,
            .percent => |pct| vw * (pct * 0.01),
            else => vw,
        };
        const h_avail = switch (self.resolveHeightSpec(style)) {
            .px => |px_h| px_h,
            .percent => |pct| vh * (pct * 0.01),
            else => vh,
        };
        const anchored = resolveAnchorPos(style.anchor, 0.0, 0.0, vw, vh, w, h_avail);
        const rx = style.left orelse if (style.right) |r| @max(0.0, vw - w - r) else anchored.x;
        const ry = style.top orelse if (style.bottom) |b| @max(0.0, vh - h_avail - b) else anchored.y;
        self.layoutNode(idx, rx, ry, vw, vh);
        // An auto-height root anchored to the bottom only knows its height after layout.
        if (style.top == null and self.resolveHeightSpec(style) == .auto) {
            if (style.bottom) |b| {
                const final_y = @max(0.0, vh - self.nodes.items[idx].layout.height - b);
                if (final_y != ry) self.layoutNode(idx, rx, final_y, vw, vh);
            }
        }
    }

    fn resolveAnchorPos(anchor: Anchor, ox: f32, oy: f32, pw: f32, ph: f32, cw: f32, ch: f32) struct { x: f32, y: f32 } {
        return switch (anchor) {
            .none, .top_left => .{ .x = ox, .y = oy },
            .top_center => .{ .x = ox + (pw - cw) * 0.5, .y = oy },
            .top_right => .{ .x = ox + @max(@as(f32, 0.0), pw - cw), .y = oy },
            .center_left => .{ .x = ox, .y = oy + (ph - ch) * 0.5 },
            .center => .{ .x = ox + (pw - cw) * 0.5, .y = oy + (ph - ch) * 0.5 },
            .center_right => .{ .x = ox + @max(@as(f32, 0.0), pw - cw), .y = oy + (ph - ch) * 0.5 },
            .bottom_left => .{ .x = ox, .y = oy + @max(@as(f32, 0.0), ph - ch) },
            .bottom_center => .{ .x = ox + (pw - cw) * 0.5, .y = oy + @max(@as(f32, 0.0), ph - ch) },
            .bottom_right => .{ .x = ox + @max(@as(f32, 0.0), pw - cw), .y = oy + @max(@as(f32, 0.0), ph - ch) },
        };
    }

    fn estimateIntrinsicWidth(self: *const UiTree, idx: usize, avail_w: f32) f32 {
        const node = &self.nodes.items[idx];
        const pad = node.style.resolvedPadding();
        switch (self.resolveWidthSpec(node.style)) {
            .px => |px_w| return clampSize(px_w, node.style.min_width, node.style.max_width),
            .percent => |pct| return clampSize(avail_w * (pct * 0.01), node.style.min_width, node.style.max_width),
            .grow => return avail_w,
            .auto => {
                if (self.measure_hook) |mh| {
                    if (self.idOf(idx)) |nid| {
                        if (mh(self.hook_ctx, self, nid, avail_w, std.math.inf(f32))) |measured| {
                            return clampSize(@max(measured.width, node.style.min_width), node.style.min_width, @min(avail_w, node.style.max_width));
                        }
                    }
                }
                if (node.kind == .label or node.kind == .button) {
                    const raw_w = if (node.rich_text)
                        RichTextFlow.measure(self, idx, 0)[0]
                    else
                        self.measureTextWidthForFont(self.resolveFontId(node.style), node.text, self.resolveUnscaledFontScale(node.style));
                    const txt_w = raw_w + pad.left + pad.right;
                    return clampSize(@max(txt_w, node.style.min_width), node.style.min_width, @min(avail_w, node.style.max_width));
                }
                return clampSize(avail_w, node.style.min_width, node.style.max_width);
            },
        }
    }

    fn estimateAutoRowChildWidth(self: *const UiTree, c_idx: usize, inner_w: f32) ?f32 {
        const c_node = &self.nodes.items[c_idx];
        if (c_node.children.items.len != 0 and !c_node.style.fit_text and !c_node.rich_text) return null;
        if (self.measure_hook) |mh| {
            if (self.idOf(c_idx)) |nid| {
                if (mh(self.hook_ctx, self, nid, inner_w, std.math.inf(f32))) |measured| {
                    return clampSize(@max(measured.width, c_node.style.min_width), c_node.style.min_width, @min(inner_w, c_node.style.max_width));
                }
            }
        }
        if (c_node.kind == .label or c_node.kind == .button) {
            return self.estimateIntrinsicWidth(c_idx, inner_w);
        }
        return null;
    }

    fn layoutNode(self: *UiTree, idx: usize, x: f32, y: f32, avail_w: f32, avail_h: f32) void {
        const style = self.nodes.items[idx].style;
        if (!style.visible) {
            self.nodes.items[idx].layout = .{ .x = x, .y = y, .width = 0, .height = 0 };
            return;
        }

        const pad = style.resolvedPadding();
        const gap = style.gap;
        const dir = style.direction;
        const w_spec = self.resolveWidthSpec(style);
        const h_spec = self.resolveHeightSpec(style);
        const hook_measured = if (self.measure_hook) |mh| blk: {
            if (w_spec == .auto or h_spec == .auto) {
                if (self.idOf(idx)) |nid| {
                    break :blk mh(self.hook_ctx, self, nid, avail_w, avail_h);
                }
            }
            break :blk null;
        } else null;

        const w_raw: f32 = switch (w_spec) {
            .px => |px_w| px_w,
            .percent => |pct| avail_w * (pct * 0.01),
            .grow => avail_w,
            .auto => if (hook_measured) |hm| hm.width else avail_w,
        };
        const w = clampSize(w_raw, style.min_width, style.max_width);
        const inner_w = @max(@as(f32, 0.0), w - pad.left - pad.right);
        const inner_h = @max(@as(f32, 0.0), avail_h - pad.top - pad.bottom);

        // Count visible relative children and collect grow weights.
        var rel_count: usize = 0;
        var total_grow: f32 = 0;
        var fixed_main: f32 = 0;
        const children_len = self.nodes.items[idx].children.items.len;

        for (0..children_len) |ci| {
            const c_idx = self.nodes.items[idx].children.items[ci];
            const c_node = &self.nodes.items[c_idx];
            if (!c_node.alive or !c_node.style.visible or c_node.style.outOfFlow()) continue;
            rel_count += 1;
            if (dir == .row) {
                switch (self.resolveWidthSpec(c_node.style)) {
                    .grow => |g| total_grow += @max(@as(f32, 0.01), g),
                    .px => |px_w| fixed_main += px_w,
                    .percent => |pct| fixed_main += inner_w * (pct * 0.01),
                    .auto => {
                        if (self.estimateAutoRowChildWidth(c_idx, inner_w)) |auto_w| {
                            fixed_main += auto_w;
                        } else {
                            total_grow += 1.0;
                        }
                    },
                }
            } else {
                switch (self.resolveHeightSpec(c_node.style)) {
                    .grow => |g| total_grow += @max(@as(f32, 0.01), g),
                    .px => |px_h| fixed_main += px_h,
                    .percent => |pct| fixed_main += inner_h * (pct * 0.01),
                    .auto => {},
                }
            }
        }

        const total_gap = if (rel_count > 1) gap * @as(f32, @floatFromInt(rel_count - 1)) else 0.0;
        const avail_for_grow = if (dir == .row)
            @max(@as(f32, 0.0), inner_w - fixed_main - total_gap)
        else
            @max(@as(f32, 0.0), inner_h - fixed_main - total_gap);

        const scroll_x = self.nodes.items[idx].scroll_x;
        const scroll_y = self.nodes.items[idx].scroll_y;
        var child_x = x + pad.left - scroll_x;
        var child_y = y + pad.top - scroll_y;
        var max_child_right: f32 = child_x;
        var max_child_bottom: f32 = child_y;

        // Pass 1: lay out relative children sequentially (or in grid tracks when `layout_mode == .grid`).
        if (style.layout_mode == .grid) {
            const cols: usize = @max(@as(usize, 1), @as(usize, style.grid.columns));
            const col_gap = style.grid.column_gap;
            const row_gap = style.grid.row_gap;
            const total_col_gaps = col_gap * @as(f32, @floatFromInt(if (cols > 1) cols - 1 else 0));
            const col_w = style.grid.cell_width orelse @max(@as(f32, 1.0), (inner_w - total_col_gaps) / @as(f32, @floatFromInt(cols)));

            var col_idx: usize = 0;
            var row_y: f32 = y + pad.top - scroll_y;
            var cur_row_h: f32 = 0;
            var row_occ_stack: [64]u16 = std.mem.zeroes([64]u16);
            const row_occ_heap: ?[]u16 = if (cols > row_occ_stack.len) self.allocator.alloc(u16, cols) catch null else null;
            defer if (row_occ_heap) |buf| self.allocator.free(buf);
            const row_occ: []u16 = if (row_occ_heap) |buf| blk: {
                @memset(buf, 0);
                break :blk buf;
            } else row_occ_stack[0..@min(cols, row_occ_stack.len)];
            // Tracks row-span occupancy for columns >= 64 when heap allocation fails so cells never overlap.
            var extra_col_rem: u16 = 0;

            for (0..children_len) |ci| {
                const c_idx = self.nodes.items[idx].children.items[ci];
                const c_node = &self.nodes.items[c_idx];
                if (!c_node.alive or !c_node.style.visible or c_node.style.outOfFlow()) continue;

                const span: usize = @min(cols, @max(@as(usize, 1), @as(usize, c_node.style.col_span)));
                const r_span: usize = @max(@as(usize, 1), @as(usize, c_node.style.row_span));

                // Find next available slot where `span` consecutive columns are unoccupied.
                while (true) {
                    if (col_idx + span > cols) {
                        const step_h = if (cur_row_h > 0) cur_row_h else (style.grid.cell_height orelse 0.0);
                        row_y += step_h + row_gap;
                        col_idx = 0;
                        cur_row_h = 0;
                        for (row_occ) |*occ| {
                            if (occ.* > 0) occ.* -= 1;
                        }
                        if (extra_col_rem > 0) extra_col_rem -= 1;
                        continue;
                    }
                    var blocked = false;
                    for (col_idx..col_idx + span) |c| {
                        const occ_val: u16 = if (c < row_occ.len) row_occ[c] else extra_col_rem;
                        if (occ_val > 0) {
                            blocked = true;
                            break;
                        }
                    }
                    if (!blocked) break;
                    col_idx += 1;
                }

                const cell_x = (x + pad.left - scroll_x) + @as(f32, @floatFromInt(col_idx)) * (col_w + col_gap);
                const span_w_raw = col_w * @as(f32, @floatFromInt(span)) + col_gap * @as(f32, @floatFromInt(span - 1));
                const span_w = clampSize(span_w_raw, c_node.style.min_width, c_node.style.max_width);
                const span_h_raw = if (style.grid.cell_height) |ch|
                    ch * @as(f32, @floatFromInt(r_span)) + row_gap * @as(f32, @floatFromInt(r_span - 1))
                else
                    inner_h;
                const span_h = clampSize(span_h_raw, c_node.style.min_height, c_node.style.max_height);

                self.layoutNode(c_idx, cell_x, row_y, span_w, span_h);
                const c_rect = self.nodes.items[c_idx].layout;
                if (c_rect.x + c_rect.width > max_child_right) max_child_right = c_rect.x + c_rect.width;
                if (c_rect.y + c_rect.height > max_child_bottom) max_child_bottom = c_rect.y + c_rect.height;
                if (r_span == 1) {
                    if (c_rect.height > cur_row_h) cur_row_h = c_rect.height;
                } else if (style.grid.cell_height) |ch| {
                    if (ch > cur_row_h) cur_row_h = ch;
                }

                if (r_span > 1) {
                    const rem: u16 = @intCast(@min(@as(usize, std.math.maxInt(u16)), r_span));
                    for (col_idx..col_idx + span) |c| {
                        if (c < row_occ.len) {
                            if (rem > row_occ[c]) row_occ[c] = rem;
                        } else if (rem > extra_col_rem) {
                            extra_col_rem = rem;
                        }
                    }
                }

                col_idx += span;
                if (col_idx >= cols) {
                    row_y += cur_row_h + row_gap;
                    col_idx = 0;
                    cur_row_h = 0;
                    for (row_occ) |*occ| {
                        if (occ.* > 0) occ.* -= 1;
                    }
                    if (extra_col_rem > 0) extra_col_rem -= 1;
                }
            }
        } else if (style.layout_mode == .radial) {
            const h_spec_resolved: f32 = switch (self.resolveHeightSpec(style)) {
                .px => |px_h| clampSize(px_h, style.min_height, style.max_height),
                .percent => |pct| clampSize(avail_h * (pct * 0.01), style.min_height, style.max_height),
                .grow, .auto => avail_h,
            };
            const radial_inner_h = @max(@as(f32, 0.0), h_spec_resolved - pad.top - pad.bottom);
            const center_x = x + pad.left + inner_w * 0.5;
            const center_y = y + pad.top + radial_inner_h * 0.5;
            var r_idx: usize = 0;
            for (0..children_len) |ci| {
                const c_idx = self.nodes.items[idx].children.items[ci];
                const c_node = &self.nodes.items[c_idx];
                if (!c_node.alive or !c_node.style.visible or c_node.style.outOfFlow()) continue;

                const t: f32 = if (rel_count > 1) @as(f32, @floatFromInt(r_idx)) / @as(f32, @floatFromInt(rel_count)) else 0.0;
                const angle = style.radial.start_angle_rad + t * style.radial.sweep_angle_rad;
                const cw = switch (self.resolveWidthSpec(c_node.style)) {
                    .px => |v| v,
                    else => 40.0,
                };
                const ch = switch (self.resolveHeightSpec(c_node.style)) {
                    .px => |v| v,
                    else => 40.0,
                };

                const cx = center_x + @cos(angle) * style.radial.radius - cw * 0.5;
                const cy = center_y + @sin(angle) * style.radial.radius - ch * 0.5;
                self.layoutNode(c_idx, cx, cy, cw, ch);
                const c_rect = self.nodes.items[c_idx].layout;
                if (c_rect.x + c_rect.width > max_child_right) max_child_right = c_rect.x + c_rect.width;
                if (c_rect.y + c_rect.height > max_child_bottom) max_child_bottom = c_rect.y + c_rect.height;
                r_idx += 1;
            }
        } else if (style.flex_wrap == .wrap) {
            const origin_x = x + pad.left - scroll_x;
            const origin_y = y + pad.top - scroll_y;
            var line_x = origin_x;
            var line_y = origin_y;
            var line_cross: f32 = 0;
            var line_count: usize = 0;

            for (0..children_len) |ci| {
                const c_idx = self.nodes.items[idx].children.items[ci];
                const c_node = &self.nodes.items[c_idx];
                if (!c_node.alive or !c_node.style.visible or c_node.style.outOfFlow()) continue;

                const slot_w: f32 = if (dir == .row) blk: {
                    switch (self.resolveWidthSpec(c_node.style)) {
                        .grow => |g| break :blk if (total_grow > 0) avail_for_grow * (@max(@as(f32, 0.01), g) / total_grow) else 0,
                        .px => |px_w| break :blk px_w,
                        .percent => break :blk inner_w,
                        .auto => {
                            if (self.estimateAutoRowChildWidth(c_idx, inner_w)) |auto_w| {
                                break :blk auto_w;
                            }
                            break :blk if (total_grow > 0) avail_for_grow * (1.0 / total_grow) else inner_w;
                        },
                    }
                } else inner_w;

                const slot_h: f32 = if (dir == .column) blk: {
                    switch (self.resolveHeightSpec(c_node.style)) {
                        .grow => |g| break :blk if (total_grow > 0) avail_for_grow * (@max(@as(f32, 0.01), g) / total_grow) else inner_h,
                        else => break :blk inner_h,
                    }
                } else inner_h;

                self.layoutNode(c_idx, line_x, line_y, slot_w, slot_h);
                var c_rect = self.nodes.items[c_idx].layout;

                if (dir == .row) {
                    if (line_count > 0 and (line_x - origin_x) + c_rect.width > inner_w + 0.1) {
                        line_x = origin_x;
                        line_y += line_cross + gap;
                        line_cross = 0;
                        line_count = 0;
                        self.shiftSubtree(c_idx, line_x - c_rect.x, line_y - c_rect.y);
                        c_rect = self.nodes.items[c_idx].layout;
                    }
                    line_x += c_rect.width + gap;
                    if (c_rect.height > line_cross) line_cross = c_rect.height;
                } else {
                    if (line_count > 0 and (line_y - origin_y) + c_rect.height > inner_h + 0.1) {
                        line_y = origin_y;
                        line_x += line_cross + gap;
                        line_cross = 0;
                        line_count = 0;
                        self.shiftSubtree(c_idx, line_x - c_rect.x, line_y - c_rect.y);
                        c_rect = self.nodes.items[c_idx].layout;
                    }
                    line_y += c_rect.height + gap;
                    if (c_rect.width > line_cross) line_cross = c_rect.width;
                }
                line_count += 1;

                if (c_rect.x + c_rect.width > max_child_right) max_child_right = c_rect.x + c_rect.width;
                if (c_rect.y + c_rect.height > max_child_bottom) max_child_bottom = c_rect.y + c_rect.height;
            }
        } else {
            var rel_seen: usize = 0;
            for (0..children_len) |ci| {
                const c_idx = self.nodes.items[idx].children.items[ci];
                const c_node = &self.nodes.items[c_idx];
                if (!c_node.alive or !c_node.style.visible or c_node.style.outOfFlow()) continue;

                const slot_w: f32 = if (dir == .row) blk: {
                    switch (self.resolveWidthSpec(c_node.style)) {
                        .grow => |g| break :blk if (total_grow > 0) avail_for_grow * (@max(@as(f32, 0.01), g) / total_grow) else 0,
                        .px => |px_w| break :blk px_w,
                        .percent => break :blk inner_w,
                        .auto => {
                            if (self.estimateAutoRowChildWidth(c_idx, inner_w)) |auto_w| {
                                break :blk auto_w;
                            }
                            break :blk if (total_grow > 0) avail_for_grow * (1.0 / total_grow) else inner_w;
                        },
                    }
                } else inner_w;

                const slot_h: f32 = if (dir == .column) blk: {
                    switch (self.resolveHeightSpec(c_node.style)) {
                        .grow => |g| break :blk if (total_grow > 0) avail_for_grow * (@max(@as(f32, 0.01), g) / total_grow) else inner_h,
                        else => break :blk inner_h,
                    }
                } else inner_h;

                self.layoutNode(c_idx, child_x, child_y, slot_w, slot_h);
                const c_rect = self.nodes.items[c_idx].layout;

                if (c_rect.x + c_rect.width > max_child_right) max_child_right = c_rect.x + c_rect.width;
                if (c_rect.y + c_rect.height > max_child_bottom) max_child_bottom = c_rect.y + c_rect.height;

                rel_seen += 1;
                if (rel_seen < rel_count) {
                    if (dir == .column) {
                        child_y += c_rect.height + gap;
                    } else {
                        child_x += c_rect.width + gap;
                    }
                }
            }
        }

        const content_w = (max_child_right - (x + pad.left - scroll_x)) + pad.left + pad.right;
        var content_h = (max_child_bottom - (y + pad.top - scroll_y)) + pad.top + pad.bottom;
        const has_rich_text = self.nodes.items[idx].rich_text and self.nodes.items[idx].text.len > 0;
        if (has_rich_text) {
            for (0..children_len) |ci| {
                const c_idx = self.nodes.items[idx].children.items[ci];
                const c_style = self.nodes.items[c_idx].style;
                if (c_style.position != .in_text) continue;
                const child_w = if (self.resolveWidthSpec(c_style) == .auto) self.estimateIntrinsicWidth(c_idx, inner_w) else inner_w;
                self.layoutNode(c_idx, x + pad.left, y + pad.top, child_w, inner_h);
            }
            content_h = @max(content_h, RichTextFlow.measure(self, idx, inner_w)[1] + pad.top + pad.bottom);
        }

        const computed_h_raw: f32 = switch (h_spec) {
            .px => |px_h| px_h,
            .percent => |pct| avail_h * (pct * 0.01),
            .grow => avail_h,
            .auto => blk: {
                if (hook_measured) |hm| {
                    const base_h = if (children_len == 0) hm.height else @max(hm.height, content_h);
                    break :blk @max(style.min_height, base_h);
                }
                break :blk @max(style.min_height, content_h);
            },
        };
        const computed_h = clampSize(computed_h_raw, style.min_height, style.max_height);

        self.nodes.items[idx].layout = .{
            .x = x,
            .y = y,
            .width = w,
            .height = computed_h,
        };
        self.nodes.items[idx].content_width = content_w;
        self.nodes.items[idx].content_height = content_h;

        // Clamp scroll offsets to valid range.
        const max_scroll_y = @max(@as(f32, 0.0), content_h - computed_h);
        const max_scroll_x = @max(@as(f32, 0.0), content_w - w);
        self.nodes.items[idx].scroll_y = std.math.clamp(self.nodes.items[idx].scroll_y, 0.0, max_scroll_y);
        self.nodes.items[idx].scroll_x = std.math.clamp(self.nodes.items[idx].scroll_x, 0.0, max_scroll_x);

        // Pass 2: align cross-axis and position `.absolute` children relative to finalized parent box.
        const final_inner_h = @max(@as(f32, 0.0), computed_h - pad.top - pad.bottom);
        for (0..children_len) |ci| {
            const c_idx = self.nodes.items[idx].children.items[ci];
            const c_node = &self.nodes.items[c_idx];
            if (!c_node.alive or !c_node.style.visible) continue;

            if (c_node.style.position == .fixed) {
                self.layoutAbsoluteRoot(c_idx, self.layout_viewport[0], self.layout_viewport[1]);
            } else if (c_node.style.position == .absolute) {
                const aw: f32 = switch (self.resolveWidthSpec(c_node.style)) {
                    .px => |px_w| px_w,
                    .percent => |pct| w * (pct * 0.01),
                    else => inner_w,
                };
                const ah: f32 = switch (self.resolveHeightSpec(c_node.style)) {
                    .px => |px_h| px_h,
                    .percent => |pct| computed_h * (pct * 0.01),
                    else => final_inner_h,
                };
                const anchored = resolveAnchorPos(c_node.style.anchor, x + pad.left, y + pad.top, inner_w, final_inner_h, aw, ah);
                const ax = if (c_node.style.left) |l|
                    x + l
                else if (c_node.style.right) |r|
                    x + w - aw - r
                else
                    anchored.x;
                const ay = if (c_node.style.top) |t|
                    y + t
                else if (c_node.style.bottom) |b|
                    y + computed_h - ah - b
                else
                    anchored.y;
                const child_avail_w = switch (self.resolveWidthSpec(c_node.style)) {
                    .percent => w,
                    else => inner_w,
                };
                const child_avail_h = switch (self.resolveHeightSpec(c_node.style)) {
                    .percent => computed_h,
                    else => final_inner_h,
                };
                self.layoutNode(c_idx, ax, ay, child_avail_w, child_avail_h);
            } else if (c_node.style.position == .in_text) {
                continue;
            } else if (dir == .row) {
                const eff_align = c_node.style.align_self orelse style.align_items;
                if (eff_align == .center) {
                    const dy = (final_inner_h - c_node.layout.height) * 0.5;
                    if (@abs(dy) > 0.1) self.shiftSubtree(c_idx, 0, dy);
                } else if (eff_align == .end) {
                    const dy = final_inner_h - c_node.layout.height;
                    if (@abs(dy) > 0.1) self.shiftSubtree(c_idx, 0, dy);
                }
            } else if (dir == .column) {
                const eff_align = c_node.style.align_self orelse style.align_items;
                if (eff_align == .center) {
                    const dx = (inner_w - c_node.layout.width) * 0.5;
                    if (@abs(dx) > 0.1) self.shiftSubtree(c_idx, dx, 0);
                } else if (eff_align == .end) {
                    const dx = inner_w - c_node.layout.width;
                    if (@abs(dx) > 0.1) self.shiftSubtree(c_idx, dx, 0);
                }
            }
        }

        if (has_rich_text and children_len > 0) self.placeInlineNodes(idx, x + pad.left, y + pad.top, inner_w, final_inner_h);

        // Cross-check main-axis justification (`center` / `end`) for `.column` and `.row` containers.
        if (rel_count > 0 and (style.justify_content == .center or style.justify_content == .end)) {
            if (dir == .column) {
                const used_h = @max(@as(f32, 0.0), max_child_bottom - (y + pad.top - scroll_y));
                const extra_h = @max(@as(f32, 0.0), final_inner_h - used_h);
                const shift_y = if (style.justify_content == .center) extra_h * 0.5 else extra_h;
                if (shift_y > 0.1) {
                    for (0..children_len) |ci| {
                        const c_idx = self.nodes.items[idx].children.items[ci];
                        if (self.nodes.items[c_idx].alive and self.nodes.items[c_idx].style.visible and !self.nodes.items[c_idx].style.outOfFlow()) {
                            self.shiftSubtree(c_idx, 0, shift_y);
                        }
                    }
                }
            } else {
                const used_w = @max(@as(f32, 0.0), max_child_right - (x + pad.left - scroll_x));
                const extra_w = @max(@as(f32, 0.0), inner_w - used_w);
                const shift_x = if (style.justify_content == .center) extra_w * 0.5 else extra_w;
                if (shift_x > 0.1) {
                    for (0..children_len) |ci| {
                        const c_idx = self.nodes.items[idx].children.items[ci];
                        if (self.nodes.items[c_idx].alive and self.nodes.items[c_idx].style.visible and !self.nodes.items[c_idx].style.outOfFlow()) {
                            self.shiftSubtree(c_idx, shift_x, 0);
                        }
                    }
                }
            }
        }

        if (self.arrange_hook) |ah| {
            if (self.idOf(idx)) |nid| {
                ah(self.hook_ctx, self, nid, self.nodes.items[idx].layout);
            }
        }
    }

    /// Moves the `.in_text` children that the text names to their place in the text, which starts at `x`, wraps at
    /// `width` and is centered in `height`.
    fn placeInlineNodes(self: *UiTree, idx: usize, x: f32, y: f32, width: f32, height: f32) void {
        const unit = self.uiUnit();
        const top = y + @max(0.0, (height - RichTextFlow.measure(self, idx, width)[1]) * 0.5);
        var flow = RichTextFlow.init(self, idx, width);
        while (flow.next()) |item| {
            const c_idx = flow.child(item.span) orelse continue;
            const at = self.nodes.items[c_idx].layout;
            self.shiftSubtree(c_idx, x + item.x / unit - at.x, top + item.y / unit - at.y);
        }
    }

    /// Window pixels per UI unit, before the DPI scale.
    fn uiUnit(self: *const UiTree) f32 {
        return if (self.ui_scale > 0.0) self.ui_scale else 1.0;
    }

    fn shiftSubtree(self: *UiTree, idx: usize, dx: f32, dy: f32) void {
        const node = &self.nodes.items[idx];
        node.layout.x += dx;
        node.layout.y += dy;
        for (node.children.items) |c_idx| {
            if (self.nodes.items[c_idx].style.position != .fixed) self.shiftSubtree(c_idx, dx, dy);
        }
    }

    fn hitTestPortalsInLayer(self: *const UiTree, layer: UiLayer, px: f32, py: f32) ?usize {
        var p_idx = self.nodes.items.len;
        while (p_idx > 0) {
            p_idx -= 1;
            const node = &self.nodes.items[p_idx];
            if (!node.alive or !node.style.visible or !node.style.escapesParent() or node.style.layer != layer) continue;
            if (!self.isEffectivelyVisible(p_idx)) continue;
            var anc_blocked = false;
            var cur = node.parent;
            while (cur) |a_idx| {
                if (a_idx >= self.nodes.items.len) {
                    anc_blocked = true;
                    break;
                }
                const anc = &self.nodes.items[a_idx];
                if (!anc.alive or !anc.style.visible or anc.style.opacity <= 0.0 or anc.style.pointer_events == .none) {
                    anc_blocked = true;
                    break;
                }
                cur = anc.parent;
            }
            if (anc_blocked) continue;
            const anc_tr = if (node.style.position == .fixed) UiTransform2D{} else if (node.parent) |p| self.computeAccumulatedTransform(p) else UiTransform2D{};
            if (self.hitTestNode(p_idx, px, py, true, anc_tr)) |hit| {
                return hit;
            }
        }
        return null;
    }

    /// Hit-tests all visible roots (and portals) in exact reverse composition order:
    /// `.modal` portals -> `.modal` roots -> `.overlay` portals -> `.base` portals -> `.overlay` roots -> `.base` roots.
    /// Link target under a point in the rich-text flow, measured from the text origin in window pixels.
    /// Spaces beside the link text are not part of the hit region. Null when the node is not rich text
    /// or the point misses every link piece.
    pub fn hitRichTextLink(self: *const UiTree, idx: usize, x: f32, y: f32) ?[]const u8 {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive or !self.nodes.items[idx].rich_text) return null;
        const node = &self.nodes.items[idx];
        var flow = RichTextFlow.init(self, idx, node.layout.width);
        return flow.linkAt(x, y);
    }

    pub fn hitTest(self: *const UiTree, px_screen: f32, py_screen: f32) ?usize {
        const pt = self.screenToUi(px_screen, py_screen);
        const px = pt.x;
        const py = pt.y;

        var oi = self.roots.items.len;
        while (oi > 0) {
            oi -= 1;
            const root_idx = self.roots.items[oi];
            if (!self.nodes.items[root_idx].style.visible or !self.isRaisedOverModal(root_idx)) continue;
            if (self.hitTestNode(root_idx, px, py, false, .{})) |hit| return hit;
        }
        if (self.hitTestPortalsInLayer(.modal, px, py)) |hit| return hit;
        var mi = self.roots.items.len;
        while (mi > 0) {
            mi -= 1;
            const root_idx = self.roots.items[mi];
            const root = &self.nodes.items[root_idx];
            if (!root.alive or !root.style.visible or root.style.layer != .modal) continue;
            if (self.hitTestNode(root_idx, px, py, false, .{})) |hit| {
                return hit;
            }
        }
        // Modal layers block hit-testing on lower layers when visible.
        for (self.roots.items) |root_idx| {
            const root = &self.nodes.items[root_idx];
            if (root.alive and root.style.visible and root.style.layer == .modal) {
                return root_idx;
            }
        }

        const non_modal_layers = [2]UiLayer{ .overlay, .base };
        for (non_modal_layers) |layer| {
            if (self.hitTestPortalsInLayer(layer, px, py)) |hit| return hit;
        }
        for (non_modal_layers) |layer| {
            var i = self.roots.items.len;
            while (i > 0) {
                i -= 1;
                const root_idx = self.roots.items[i];
                const root = &self.nodes.items[root_idx];
                if (!root.alive or !root.style.visible or root.style.layer != layer) continue;
                if (self.hitTestNode(root_idx, px, py, false, .{})) |hit| {
                    return hit;
                }
            }
        }
        return null;
    }

    fn hitTestNode(self: *const UiTree, idx: usize, px_raw: f32, py_raw: f32, allow_portal_self: bool, parent_tr: UiTransform2D) ?usize {
        const node = &self.nodes.items[idx];
        if (!node.alive or !node.style.visible or node.style.opacity <= 0.0 or node.style.pointer_events == .none) return null;
        if (node.style.escapesParent() and !allow_portal_self) return null;
        const tr = node.style.transform;
        const cx = node.layout.x + node.layout.width * 0.5;
        const cy = node.layout.y + node.layout.height * 0.5;
        const lx = cx * (1.0 - tr.scale_x) + tr.translate_x;
        const ly = cy * (1.0 - tr.scale_y) + tr.translate_y;
        const eff_sx = parent_tr.scale_x * tr.scale_x;
        const eff_sy = parent_tr.scale_y * tr.scale_y;
        const sx = if (@abs(eff_sx) > 1e-5) eff_sx else 1.0;
        const sy = if (@abs(eff_sy) > 1e-5) eff_sy else 1.0;
        const eff_tx = parent_tr.translate_x + lx * parent_tr.scale_x;
        const eff_ty = parent_tr.translate_y + ly * parent_tr.scale_y;
        const px = (px_raw - eff_tx) / sx;
        const py = (py_raw - eff_ty) / sy;
        if (!node.layout.contains(px, py)) return null;

        var i = node.children.items.len;
        while (i > 0) {
            i -= 1;
            if (self.hitTestNode(node.children.items[i], px, py, false, .{})) |child_hit| {
                return child_hit;
            }
        }
        if (node.style.pointer_events == .children_only) return null;
        if (node.style.pointer_events == .block) return idx;
        if (!node.pickable) return null;
        return idx;
    }

    /// Updates hover, active press, and pointer capture state for the current frame.
    pub fn updatePointer(self: *UiTree, px: f32, py: f32, down: bool, clicked: bool, released: bool) ?usize {
        if (self.focused_node != null) {
            self.caret_phase = @mod(self.caret_phase + self.frame_dt_s, 1.0);
        }
        if (self.hovered_node) |prev_h| {
            if (prev_h < self.nodes.items.len) self.nodes.items[prev_h].hovered = false;
        }
        const hit = self.hitTest(px, py);
        if (hit) |h| {
            if (!self.nodes.items[h].disabled) {
                self.nodes.items[h].hovered = true;
                self.hovered_node = h;
            } else {
                self.hovered_node = null;
            }
        } else {
            self.hovered_node = null;
        }

        if (clicked) {
            self.focus_visible = false;
            if (hit) |h| {
                if (!self.nodes.items[h].disabled) {
                    self.pressed_node = h;
                    self.pointer_capture_node = h;
                    self.nodes.items[h].pressed = true;
                }
            }
        }

        if (released or !down) {
            if (self.pressed_node) |p| {
                if (p < self.nodes.items.len) self.nodes.items[p].pressed = false;
            }
            self.pressed_node = null;
            self.pointer_capture_node = null;
        }

        return self.pointer_capture_node orelse self.hovered_node;
    }

    /// Handles a pointer click, updating focus and emitting `ui.action` when configured.
    pub fn handlePointerClick(self: *UiTree, px: f32, py: f32, events: *engine.EventBus) ?usize {
        const hit = self.hitTest(px, py) orelse return null;
        if (self.nodes.items[hit].disabled) return hit;

        self.setFocus(hit, false);

        const action = self.nodes.items[hit].action;
        if (action.len > 0) {
            events.post(.{
                .name = "ui.action",
                .payload = action,
                .entity_handle = @bitCast(self.idOf(hit) orelse UiNodeId{ .index = 0, .generation = 0 }),
            }) catch {};
        }
        return hit;
    }

    /// Moves focus to `target_idx` (or clears focus if `null`).
    pub fn setFocus(self: *UiTree, target_idx: ?usize, via_keyboard: bool) void {
        if (self.focused_node) |prev| {
            if (prev < self.nodes.items.len) {
                self.nodes.items[prev].focused = false;
                self.nodes.items[prev].focus_visible = false;
                if (self.nodes.items[prev].kind == .textbox) {
                    self.nodes.items[prev].selected = false;
                }
            }
        }
        self.focus_visible = via_keyboard;
        if (target_idx) |idx| {
            if (idx < self.nodes.items.len and self.nodes.items[idx].alive and !self.nodes.items[idx].disabled) {
                if (self.focused_node != idx) {
                    self.caret_phase = 0.0;
                    self.text_cursor = self.nodes.items[idx].text.len;
                    self.selection_anchor = null;
                    self.clearPreedit();
                }
                self.focused_node = idx;
                self.nodes.items[idx].focused = true;
                self.nodes.items[idx].focus_visible = via_keyboard;
                return;
            }
        }
        self.focused_node = null;
        self.clearPreedit();
    }

    /// True when `idx` is alive and it and every ancestor is visible.
    pub fn isEffectivelyVisible(self: *const UiTree, idx: usize) bool {
        var cur: ?usize = idx;
        while (cur) |i| {
            if (i >= self.nodes.items.len) return false;
            const n = &self.nodes.items[i];
            if (!n.alive or !n.style.visible) return false;
            cur = n.parent;
        }
        return true;
    }

    /// True when `idx` is `ancestor` or lies inside its subtree.
    pub fn isInSubtree(self: *const UiTree, idx: usize, ancestor: usize) bool {
        var cur: ?usize = idx;
        while (cur) |i| {
            if (i == ancestor) return true;
            if (i >= self.nodes.items.len) return false;
            cur = self.nodes.items[i].parent;
        }
        return false;
    }

    /// Re-resolves every themed colour. `resolve` receives each non-zero `*_ref` and returns
    /// the current colour, or `null` to keep the stored one.
    pub fn recolor(self: *UiTree, context: *const anyopaque, resolve: *const fn (context: *const anyopaque, ref: u32) ?graphics.Color) void {
        for (self.nodes.items) |*n| {
            if (!n.alive) continue;
            if (n.style.bg_ref != 0) {
                if (resolve(context, n.style.bg_ref)) |c| n.style.bg_color = c;
            }
            if (n.style.text_ref != 0) {
                if (resolve(context, n.style.text_ref)) |c| n.style.text_color = c;
            }
            if (n.style.border_ref != 0) {
                if (resolve(context, n.style.border_ref)) |c| n.style.border_color = c;
            }
            if (n.style.icon_ref != 0 and n.paint_extra == .icon) {
                if (resolve(context, n.style.icon_ref)) |c| n.paint_extra.icon.color = c;
            }
        }
        self.markPaintDirty();
    }

    /// Declares `owner_idx` as the logical owner of the root node `idx` (a popup, menu or tooltip
    /// that lives outside its owner's layout). An owned root is destroyed with its owner, belongs
    /// to the owner's modal focus scope, and is painted and hit-tested above the owner's modal.
    /// Pass `null` to remove the relation.
    pub fn setOwner(self: *UiTree, idx: usize, owner_idx: ?usize) void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        self.nodes.items[idx].owner = if (owner_idx) |o| self.idOf(o) else null;
        self.markPaintDirty();
    }

    /// Returns the parent of `idx`, or its owner when `idx` is an owned root.
    pub fn logicalParent(self: *const UiTree, idx: usize) ?usize {
        if (idx >= self.nodes.items.len) return null;
        const n = &self.nodes.items[idx];
        if (n.parent) |p| return p;
        if (n.owner) |o| return self.resolveId(o);
        return null;
    }

    /// Like `isInSubtree`, but also follows ownership from popups back to their owners.
    pub fn isInScope(self: *const UiTree, idx: usize, ancestor: usize) bool {
        var cur: ?usize = idx;
        var guard: usize = 0;
        while (cur) |i| : (guard += 1) {
            if (i == ancestor) return true;
            if (guard > self.nodes.items.len) return false;
            cur = self.logicalParent(i);
        }
        return false;
    }

    /// True when `idx` is an owned `.overlay` root whose owner chain reaches a visible modal.
    fn isRaisedOverModal(self: *const UiTree, idx: usize) bool {
        const n = &self.nodes.items[idx];
        if (!n.alive or n.parent != null or n.owner == null or n.style.layer != .overlay) return false;
        var cur: ?usize = self.logicalParent(idx);
        var guard: usize = 0;
        while (cur) |i| : (guard += 1) {
            const c = &self.nodes.items[i];
            if (c.parent == null and c.style.layer == .modal) return c.alive and c.style.visible;
            if (guard > self.nodes.items.len) return false;
            cur = self.logicalParent(i);
        }
        return false;
    }

    /// Destroys every owned root whose owner no longer exists.
    fn sweepOrphanedRoots(self: *UiTree) void {
        var i: usize = 0;
        while (i < self.roots.items.len) {
            const r = self.roots.items[i];
            const owner = self.nodes.items[r].owner;
            if (owner != null and self.resolveId(owner.?) == null) {
                _ = self.roots.orderedRemove(i);
                self.destroySubtreeRecursive(r);
                i = 0; // Destroying may orphan further roots and reorder the list.
                continue;
            }
            i += 1;
        }
    }

    /// Returns the topmost visible root in `UiLayer.modal` (the focus scope while a modal is open).
    pub fn activeModalRoot(self: *const UiTree) ?usize {
        var i = self.roots.items.len;
        while (i > 0) {
            i -= 1;
            const r = self.roots.items[i];
            if (r < self.nodes.items.len) {
                const n = &self.nodes.items[r];
                if (n.alive and n.style.visible and n.style.layer == .modal) return r;
            }
        }
        return null;
    }

    fn isFocusCandidate(self: *const UiTree, idx: usize, modal: ?usize) bool {
        const n = &self.nodes.items[idx];
        if (!n.alive or n.disabled or !n.focusable or !self.isEffectivelyVisible(idx)) return false;
        if (modal) |m| return self.isInScope(idx, m);
        return true;
    }

    /// Drops focus when the focused node was destroyed, hidden (itself or via an ancestor such as a
    /// closed popover), or sits outside the active modal, so keyboard input never reaches
    /// invisible or blocked widgets.
    pub fn sanitizeFocus(self: *UiTree) void {
        const modal = self.activeModalRoot();
        if (modal) |m| {
            if (self.focused_node) |pf| {
                if (pf < self.nodes.items.len and self.nodes.items[pf].alive and !self.isInScope(pf, m)) {
                    self.modal_restore_focus = self.idOf(pf);
                }
            }
            self.last_modal_root = m;
        } else if (self.last_modal_root != null) {
            self.last_modal_root = null;
            if (self.modal_restore_focus) |rid| {
                self.modal_restore_focus = null;
                if (self.resolveId(rid)) |ridx| {
                    if (self.isEffectivelyVisible(ridx) and !self.nodes.items[ridx].disabled) {
                        self.setFocus(ridx, self.focus_visible);
                        return;
                    }
                }
            }
        }

        const f = self.focused_node orelse return;
        const valid = f < self.nodes.items.len and self.nodes.items[f].alive and
            self.isEffectivelyVisible(f) and (modal == null or self.isInScope(f, modal.?));
        if (!valid) self.setFocus(null, false);
    }

    /// Returns `idx` or its nearest ancestor that is focusable, if any.
    pub fn focusableAncestorOrSelf(self: *const UiTree, idx: usize) ?usize {
        var cur: ?usize = idx;
        while (cur) |i| {
            if (i >= self.nodes.items.len) return null;
            const n = &self.nodes.items[i];
            if (n.alive and n.focusable and !n.disabled) return i;
            cur = n.parent;
        }
        return null;
    }

    /// Moves keyboard focus to the next (or previous) focusable node in tree order, wrapping at the
    /// ends. Hidden nodes (including children of hidden ancestors) are skipped, and while a modal
    /// is open focus is confined to it. Any number of focusable nodes is supported.
    pub fn focusNext(self: *UiTree, reverse: bool) ?usize {
        const modal = self.activeModalRoot();
        var order: std.ArrayList(usize) = .empty;
        defer order.deinit(self.allocator);
        for (self.roots.items) |root| {
            if (self.nodes.items[root].owner != null) continue;
            self.appendFocusOrder(root, modal, &order, 0) catch return null;
        }
        if (order.items.len == 0) return null;
        // Positive `tab_index` values come first in ascending order; the rest keep visual order.
        std.mem.sort(usize, order.items, self, struct {
            fn lessThan(tree: *UiTree, a: usize, b: usize) bool {
                return tabRank(tree.nodes.items[a].tab_index) < tabRank(tree.nodes.items[b].tab_index);
            }
        }.lessThan);

        const cur = if (self.focused_node) |f| std.mem.indexOfScalar(usize, order.items, f) else null;
        const len = order.items.len;
        const next = if (cur) |c| (if (reverse) (c + len - 1) % len else (c + 1) % len) else if (reverse) len - 1 else 0;
        const idx = order.items[next];
        self.setFocus(idx, true);
        return idx;
    }

    fn tabRank(tab_index: i32) u32 {
        return if (tab_index > 0) @intCast(tab_index) else std.math.maxInt(u32);
    }

    /// Appends focusable nodes in tree order, visiting popups right after their owner.
    fn appendFocusOrder(self: *UiTree, idx: usize, modal: ?usize, out: *std.ArrayList(usize), depth: usize) !void {
        if (depth > self.nodes.items.len) return;
        const n = &self.nodes.items[idx];
        if (!n.alive) return;
        // A negative `tab_index` leaves the node focusable by pointer only.
        if (n.tab_index >= 0 and self.isFocusCandidate(idx, modal)) try out.append(self.allocator, idx);
        for (n.children.items) |c| try self.appendFocusOrder(c, modal, out, depth + 1);
        for (self.roots.items) |root| {
            const owner = self.nodes.items[root].owner orelse continue;
            if (self.resolveId(owner) == idx) try self.appendFocusOrder(root, modal, out, depth + 1);
        }
    }

    /// Scrolls the nearest scrollable ancestor containing `(px, py)`.
    pub fn handleScroll(self: *UiTree, px: f32, py: f32, delta_y: f32) bool {
        var cur = self.hitTest(px, py);
        while (cur) |idx| {
            const n = &self.nodes.items[idx];
            if (n.scrollable and n.content_height > n.layout.height) {
                const max_sy = @max(@as(f32, 0.0), n.content_height - n.layout.height);
                n.scroll_y = std.math.clamp(n.scroll_y - delta_y * 24.0, 0.0, max_sy);
                self.markPaintDirty();
                return true;
            }
            cur = n.parent;
        }
        return false;
    }

    /// Replaces the text string owned by node `idx`.
    pub fn setNodeText(self: *UiTree, idx: usize, new_text: []const u8) !void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return error.InvalidNode;
        // Widgets write their text every frame, so equal text must not cost a layout.
        if (!std.mem.eql(u8, self.nodes.items[idx].text, new_text)) {
            const copy = try self.allocator.dupe(u8, new_text);
            self.allocator.free(self.nodes.items[idx].text);
            self.nodes.items[idx].text = copy;
            self.markLayoutDirty();
        }
        if (self.focused_node == idx) {
            self.text_cursor = @min(self.text_cursor, new_text.len);
            self.clearTextSelection();
        }
    }

    /// Returns the largest UTF-8 code point boundary `<= pos` (clamped to `text.len`).
    pub fn utf8Floor(text: []const u8, pos: usize) usize {
        var p = @min(pos, text.len);
        while (p > 0 and p < text.len and (text[p] & 0xC0) == 0x80) p -= 1;
        return p;
    }

    /// Returns the code point boundary before `pos` (0 stays 0).
    pub fn utf8Prev(text: []const u8, pos: usize) usize {
        var p = utf8Floor(text, pos);
        if (p == 0) return 0;
        p -= 1;
        while (p > 0 and (text[p] & 0xC0) == 0x80) p -= 1;
        return p;
    }

    /// Returns the code point boundary after `pos` (`text.len` stays `text.len`).
    pub fn utf8Next(text: []const u8, pos: usize) usize {
        var p = utf8Floor(text, pos);
        if (p >= text.len) return text.len;
        p += 1;
        while (p < text.len and (text[p] & 0xC0) == 0x80) p += 1;
        return p;
    }

    /// Returns the grapheme boundary before `pos`. A combining mark moves with its base.
    pub fn graphemePrev(text: []const u8, pos: usize) usize {
        return text_layout.clusters.prevGrapheme(text, pos);
    }

    /// Returns the grapheme boundary after `pos`.
    pub fn graphemeNext(text: []const u8, pos: usize) usize {
        return text_layout.clusters.nextGrapheme(text, utf8Floor(text, pos));
    }

    /// Inserts `input_text` at `text_cursor` into the focused `.textbox` node.
    /// Invalid UTF-8 is rejected (returns false) so stored text always stays valid.
    pub fn handleTextInput(self: *UiTree, input_text: []const u8) !bool {
        const idx = self.focused_node orelse return false;
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return false;
        const node = &self.nodes.items[idx];
        if (node.kind != .textbox or node.disabled or input_text.len == 0) return false;
        if (!std.unicode.utf8ValidateSlice(input_text)) return false;
        _ = try self.deleteSelection();

        const pos = utf8Floor(node.text, self.text_cursor);
        const next = try std.mem.concat(self.allocator, u8, &.{ node.text[0..pos], input_text, node.text[pos..] });
        self.allocator.free(node.text);
        node.text = next;
        self.text_cursor = pos + input_text.len;
        // An anchor left by a click would turn the edit into a selection.
        self.selection_anchor = null;
        self.caret_phase = 0.0;
        self.clearPreedit();
        return true;
    }

    /// Deletes the code point before `text_cursor` from the currently focused `.textbox` node.
    pub fn handleBackspace(self: *UiTree) !bool {
        const idx = self.focused_node orelse return false;
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return false;
        const node = &self.nodes.items[idx];
        if (node.kind == .textbox and !node.disabled and try self.deleteSelection()) return true;
        const pos = utf8Floor(node.text, self.text_cursor);
        if (node.kind != .textbox or node.disabled or pos == 0) return false;

        const start = graphemePrev(node.text, pos);
        const next = try std.mem.concat(self.allocator, u8, &.{ node.text[0..start], node.text[pos..] });
        self.allocator.free(node.text);
        node.text = next;
        self.text_cursor = start;
        self.caret_phase = 0.0;
        // An anchor left by a click would turn the edit into a selection.
        self.selection_anchor = null;
        self.clearPreedit();
        return true;
    }

    /// Deletes the code point at `text_cursor` from the currently focused `.textbox` node.
    pub fn handleDelete(self: *UiTree) !bool {
        const idx = self.focused_node orelse return false;
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return false;
        const node = &self.nodes.items[idx];
        if (node.kind == .textbox and !node.disabled and try self.deleteSelection()) return true;
        const pos = utf8Floor(node.text, self.text_cursor);
        if (node.kind != .textbox or node.disabled or pos >= node.text.len) return false;

        const end = graphemeNext(node.text, pos);
        const next = try std.mem.concat(self.allocator, u8, &.{ node.text[0..pos], node.text[end..] });
        self.allocator.free(node.text);
        node.text = next;
        self.text_cursor = pos;
        self.caret_phase = 0.0;
        // An anchor left by a click would turn the edit into a selection.
        self.selection_anchor = null;
        self.clearPreedit();
        return true;
    }

    /// Sets the uncommitted inline IME preedit string and code point selection range for the
    /// currently focused `.textbox` without modifying `UiNode.text`. Clears preedit if `text` is
    /// empty, invalid UTF-8, or no alive, enabled `.textbox` is focused.
    pub fn setPreedit(self: *UiTree, text: []const u8, selection_start: i32, selection_len: i32) void {
        if (text.len == 0) {
            self.clearPreedit();
            return;
        }
        const idx = self.focused_node orelse {
            self.clearPreedit();
            return;
        };
        if (idx >= self.nodes.items.len) {
            self.clearPreedit();
            return;
        }
        const node = &self.nodes.items[idx];
        if (!node.alive or node.disabled or node.kind != .textbox) {
            self.clearPreedit();
            return;
        }
        const bounded_len = utf8Floor(text, @min(text.len, self.preedit.buf.len));
        const clipped = text[0..bounded_len];
        if (clipped.len == 0 or !std.unicode.utf8ValidateSlice(clipped)) {
            self.clearPreedit();
            return;
        }
        if (self.preedit.len == clipped.len and
            std.mem.eql(u8, self.preedit.buf[0..self.preedit.len], clipped) and
            self.preedit.selection_start == selection_start and
            self.preedit.selection_len == selection_len)
        {
            return;
        }
        @memcpy(self.preedit.buf[0..clipped.len], clipped);
        self.preedit.len = clipped.len;
        self.preedit.selection_start = selection_start;
        self.preedit.selection_len = selection_len;
        self.caret_phase = 0.0;
        self.markPaintDirty();
    }

    /// Clears any active inline IME preedit without touching committed node text.
    pub fn clearPreedit(self: *UiTree) void {
        if (self.preedit.len == 0 and self.preedit.selection_start == -1 and self.preedit.selection_len == -1) return;
        self.preedit = .{};
        self.markPaintDirty();
    }

    /// Returns the active inline IME preedit slice for the focused `.textbox`, or `""` when none.
    pub fn activePreedit(self: *const UiTree) []const u8 {
        if (self.preedit.len == 0 or self.focusedCaretRect() == null) return "";
        return self.preedit.slice();
    }

    /// Byte range of the focused textbox selection.
    pub const TextRange = struct { start: usize, end: usize };

    fn focusedTextbox(self: *const UiTree) ?usize {
        const idx = self.focused_node orelse return null;
        if (idx >= self.nodes.items.len) return null;
        const node = &self.nodes.items[idx];
        if (!node.alive or node.kind != .textbox or node.disabled) return null;
        return idx;
    }

    /// Returns the selected range of the focused textbox, or `null` when empty.
    pub fn selectionRange(self: *const UiTree) ?TextRange {
        const idx = self.focusedTextbox() orelse return null;
        const text = self.nodes.items[idx].text;
        const anchor = utf8Floor(text, self.selection_anchor orelse return null);
        const cursor = utf8Floor(text, self.text_cursor);
        if (anchor == cursor) return null;
        return .{ .start = @min(anchor, cursor), .end = @max(anchor, cursor) };
    }

    /// Places the caret at byte offset `pos`; `extend` keeps the other end of the selection.
    /// `pos` is snapped to a grapheme boundary, so a click cannot land on a combining mark.
    pub fn setTextCursor(self: *UiTree, pos: usize, extend: bool) void {
        const idx = self.focusedTextbox() orelse return;
        if (extend) {
            if (self.selection_anchor == null) self.selection_anchor = self.text_cursor;
        } else {
            self.selection_anchor = null;
        }
        self.text_cursor = text_layout.clusters.snapGrapheme(self.nodes.items[idx].text, pos);
        self.nodes.items[idx].selected = self.selectionRange() != null;
        self.caret_phase = 0.0;
        self.markPaintDirty();
    }

    /// Collapses the selection without moving the caret.
    pub fn clearTextSelection(self: *UiTree) void {
        self.selection_anchor = null;
        const idx = self.focused_node orelse return;
        if (idx < self.nodes.items.len and self.nodes.items[idx].kind == .textbox) self.nodes.items[idx].selected = false;
    }

    /// Removes the selected text. Returns false when nothing was selected.
    pub fn deleteSelection(self: *UiTree) !bool {
        const range = self.selectionRange() orelse return false;
        const node = &self.nodes.items[self.focused_node.?];
        const next = try std.mem.concat(self.allocator, u8, &.{ node.text[0..range.start], node.text[range.end..] });
        self.allocator.free(node.text);
        node.text = next;
        node.selected = false;
        self.text_cursor = range.start;
        self.selection_anchor = null;
        self.caret_phase = 0.0;
        self.clearPreedit();
        self.markLayoutDirty();
        return true;
    }

    /// Selects the word of the focused textbox around byte offset `pos`.
    pub fn selectWordAt(self: *UiTree, pos: usize) void {
        const idx = self.focusedTextbox() orelse return;
        const text = self.nodes.items[idx].text;
        var start = utf8Floor(text, pos);
        if (start == text.len or !isWordByte(text[start])) {
            // A click just after a word selects that word.
            if (start > 0 and isWordByte(text[start - 1])) start -= 1 else return self.setTextCursor(start, false);
        }
        var end = start;
        while (end < text.len and isWordByte(text[end])) end += 1;
        while (start > 0 and isWordByte(text[start - 1])) start -= 1;
        self.setTextCursor(start, false);
        self.setTextCursor(end, true);
    }

    /// Selects all text in the currently focused `.textbox` node.
    pub fn selectAll(self: *UiTree) bool {
        const idx = self.focusedTextbox() orelse return false;
        self.selection_anchor = 0;
        self.text_cursor = self.nodes.items[idx].text.len;
        self.nodes.items[idx].selected = self.text_cursor > 0;
        self.markPaintDirty();
        return true;
    }

    /// Returns a newly allocated copy of the focused textbox selection, or `null`.
    pub fn copySelection(self: *const UiTree, allocator: std.mem.Allocator) !?[]u8 {
        const range = self.selectionRange() orelse return null;
        return try allocator.dupe(u8, self.nodes.items[self.focused_node.?].text[range.start..range.end]);
    }

    fn isWordByte(byte: u8) bool {
        // Bytes of multi-byte UTF-8 sequences count as letters.
        return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
    }

    /// Byte offset of the previous (`forward == false`) or next word boundary from the caret.
    pub fn wordBoundary(self: *const UiTree, forward: bool) usize {
        const idx = self.focusedTextbox() orelse return 0;
        const text = self.nodes.items[idx].text;
        var pos = utf8Floor(text, self.text_cursor);
        if (forward) {
            while (pos < text.len and isWordByte(text[pos])) pos += 1;
            while (pos < text.len and !isWordByte(text[pos])) pos += 1;
        } else {
            while (pos > 0 and !isWordByte(text[pos - 1])) pos -= 1;
            while (pos > 0 and isWordByte(text[pos - 1])) pos -= 1;
        }
        return pos;
    }

    /// Byte offset in textbox `idx` nearest to the window position `(x, y)`.
    /// The offset is a grapheme boundary, including a combining mark that stays with its base.
    pub fn textOffsetAt(self: *const UiTree, idx: usize, x: f32, y: f32) usize {
        const node = &self.nodes.items[idx];
        const scale: f32 = if (self.ui_scale > 0) self.ui_scale else 1;
        const font_scale = self.resolveFontScale(node.style);
        const font = self.resolveFontId(node.style);
        const pad = node.style.resolvedPadding();
        const width = @max(0, (node.layout.width - pad.left - pad.right) * scale);
        const height = @max(0, (node.layout.height - pad.top - pad.bottom) * scale);
        const line_height = 8 * font_scale;
        const step = line_height * 1.25;
        const lines = std.mem.count(u8, node.text, "\n");
        const total = line_height + @as(f32, @floatFromInt(lines)) * step;
        const top = (node.layout.y + pad.top) * scale + (if (lines > 0) -@max(0, total - height) else @max(0, (height - total) * 0.5));

        var line_start: usize = 0;
        var line_index: usize = 0;
        const wanted: usize = @intFromFloat(std.math.clamp((y - top) / @max(step, 1), 0, @as(f32, @floatFromInt(lines))));
        while (line_index < wanted) : (line_index += 1) {
            line_start = (std.mem.indexOfScalarPos(u8, node.text, line_start, '\n') orelse break) + 1;
        }
        const line_end = std.mem.indexOfScalarPos(u8, node.text, line_start, '\n') orelse node.text.len;
        const line = node.text[line_start..line_end];

        const line_width = self.measureDisplayWidth(font, line, node.mask_char, font_scale);
        const origin = (node.layout.x + pad.left) * scale + switch (node.style.text_align) {
            .left => 0,
            .center => @max(0, (width - line_width) * 0.5),
            .right => @max(0, width - line_width),
        };
        var pos: usize = 0;
        var before: f32 = 0;
        while (pos < line.len) {
            const next = graphemeNext(line, pos);
            const after = self.measureDisplayWidth(font, line[0..next], node.mask_char, font_scale);
            if (x - origin < (before + after) * 0.5) break;
            before = after;
            pos = next;
        }
        return line_start + pos;
    }

    fn graphemeColumn(text: []const u8, line_start: usize, pos: usize) usize {
        var column: usize = 0;
        var cursor = line_start;
        const target = text_layout.clusters.snapGrapheme(text, pos);
        while (cursor < target and cursor < text.len) {
            cursor = graphemeNext(text, cursor);
            column += 1;
        }
        return column;
    }

    fn byteAtGraphemeColumn(text: []const u8, line_start: usize, line_end: usize, column: usize) usize {
        var cursor = line_start;
        var remaining = column;
        while (remaining > 0 and cursor < line_end) {
            cursor = graphemeNext(text, cursor);
            remaining -= 1;
        }
        return @min(cursor, line_end);
    }

    /// Moves `text_cursor` by `delta` graphemes (`< 0` left, `> 0` right) on the focused `.textbox`.
    pub fn moveTextCursor(self: *UiTree, delta: isize) void {
        const idx = self.focused_node orelse return;
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        const text = self.nodes.items[idx].text;
        var cur = utf8Floor(text, self.text_cursor);
        var steps = if (delta < 0) -delta else delta;
        while (steps > 0) : (steps -= 1) {
            cur = if (delta < 0) graphemePrev(text, cur) else graphemeNext(text, cur);
        }
        self.text_cursor = cur;
        self.caret_phase = 0.0;
    }

    /// Moves `text_cursor` to the start (`to_end == false`) or end (`to_end == true`) of the current line.
    pub fn moveTextCursorLineEdge(self: *UiTree, to_end: bool) void {
        const idx = self.focused_node orelse return;
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        const txt = self.nodes.items[idx].text;
        const pos = @min(self.text_cursor, txt.len);
        if (!to_end) {
            const prev_nl = std.mem.lastIndexOfScalar(u8, txt[0..pos], '\n');
            self.text_cursor = if (prev_nl) |nl| nl + 1 else 0;
        } else {
            const next_nl = std.mem.indexOfScalarPos(u8, txt, pos, '\n');
            self.text_cursor = next_nl orelse txt.len;
        }
        self.caret_phase = 0.0;
    }

    /// Moves `text_cursor` up (`delta_lines < 0`) or down (`delta_lines > 0`) in multiline `.textbox` nodes.
    /// The caret keeps its grapheme column and lands on a grapheme boundary of the target line.
    pub fn moveTextCursorVertical(self: *UiTree, delta_lines: isize) void {
        const idx = self.focused_node orelse return;
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        const txt = self.nodes.items[idx].text;
        const pos = text_layout.clusters.snapGrapheme(txt, @min(self.text_cursor, txt.len));
        const cur_line_start = if (std.mem.lastIndexOfScalar(u8, txt[0..pos], '\n')) |nl| nl + 1 else 0;
        const col = graphemeColumn(txt, cur_line_start, pos);
        if (delta_lines < 0) {
            if (cur_line_start == 0) {
                self.text_cursor = 0;
            } else {
                const prev_end = cur_line_start - 1;
                const prev_start = if (std.mem.lastIndexOfScalar(u8, txt[0..prev_end], '\n')) |nl| nl + 1 else 0;
                self.text_cursor = byteAtGraphemeColumn(txt, prev_start, prev_end, col);
            }
        } else if (delta_lines > 0) {
            if (std.mem.indexOfScalarPos(u8, txt, pos, '\n')) |nl| {
                const next_start = nl + 1;
                const next_end = std.mem.indexOfScalarPos(u8, txt, next_start, '\n') orelse txt.len;
                self.text_cursor = byteAtGraphemeColumn(txt, next_start, next_end, col);
            } else {
                self.text_cursor = txt.len;
            }
        }
        self.text_cursor = text_layout.clusters.snapGrapheme(txt, self.text_cursor);
        self.caret_phase = 0.0;
    }

    /// Adjusts `scroll_y` directly on node `idx`.
    pub fn scrollNode(self: *UiTree, idx: usize, delta_y: f32) void {
        if (idx >= self.nodes.items.len or !self.nodes.items[idx].alive) return;
        self.nodes.items[idx].scroll_y = @max(0.0, self.nodes.items[idx].scroll_y + delta_y);
    }

    const PortalEntry = struct {
        idx: usize,
        ctx: UiPaintContext,
    };

    /// Maps a code point index (clamped to the code point count of `text`) to a UTF-8 byte offset.
    fn utf8CodepointByteOffset(text: []const u8, cp_index: usize) usize {
        var i: usize = 0;
        var cp: usize = 0;
        while (i < text.len and cp < cp_index) : (cp += 1) {
            i = utf8Next(text, i);
        }
        return i;
    }

    /// Measures display width of `text`, substituting `mask_char` per code point without allocating.
    fn measureDisplayWidth(self: *const UiTree, font_id: u64, text: []const u8, mask_char: ?u8, scale: f32) f32 {
        if (text.len == 0) return 0.0;
        if (mask_char) |ch| {
            const count = std.unicode.utf8CountCodepoints(text) catch text.len;
            if (count == 0) return 0.0;
            return self.measureTextWidthForFont(font_id, &.{ch}, scale) * @as(f32, @floatFromInt(count));
        }
        return self.measureTextWidthForFont(font_id, text, scale);
    }

    /// Resolves code point selection bounds and caret position inside an active `preedit` string.
    fn preeditSelectionCodepoints(preedit: []const u8, sel_start: i32, sel_len: i32) struct {
        sel_start_cp: usize,
        sel_end_cp: usize,
        caret_cp: usize,
    } {
        const total_cp = std.unicode.utf8CountCodepoints(preedit) catch preedit.len;
        if (sel_start < 0) {
            return .{ .sel_start_cp = total_cp, .sel_end_cp = total_cp, .caret_cp = total_cp };
        }
        const start_cp = @min(@as(usize, @intCast(sel_start)), total_cp);
        const len_cp: usize = if (sel_len > 0) @intCast(sel_len) else 0;
        const end_cp = @min(start_cp + len_cp, total_cp);
        return .{ .sel_start_cp = start_cp, .sel_end_cp = end_cp, .caret_cp = end_cp };
    }

    /// Emits per-line highlight or underline rectangles for byte range `[range_start, range_end)` in `raw_text`.
    fn paintTextRangeRects(
        self: *const UiTree,
        allocator: std.mem.Allocator,
        out_cmds: *std.ArrayList(graphics.DrawCommand),
        raw_text: []const u8,
        range_start: usize,
        range_end: usize,
        text_align: TextAlign,
        origin_x: f32,
        inner_w: f32,
        base_y: f32,
        line_step: f32,
        y_offset: f32,
        rect_h: f32,
        font_id: u64,
        scale: f32,
        color: graphics.Color,
    ) !void {
        if (range_end <= range_start or range_start >= raw_text.len) return;
        const clamped_end = @min(range_end, raw_text.len);
        var line_start: usize = 0;
        var line_idx: usize = 0;
        while (line_start <= raw_text.len) : (line_idx += 1) {
            const nl = std.mem.indexOfScalarPos(u8, raw_text, line_start, '\n');
            const line_end = nl orelse raw_text.len;
            if (clamped_end > line_start and range_start < line_end) {
                const seg_start = @max(range_start, line_start);
                const seg_end = @min(clamped_end, line_end);
                if (seg_end > seg_start) {
                    const line_w = self.measureTextWidthForFont(font_id, raw_text[line_start..line_end], scale);
                    const line_x = switch (text_align) {
                        .left => origin_x,
                        .center => origin_x + @max(@as(f32, 0.0), (inner_w - line_w) * 0.5),
                        .right => origin_x + @max(@as(f32, 0.0), inner_w - line_w),
                    };
                    const seg_x = line_x + self.measureTextWidthForFont(font_id, raw_text[line_start..seg_start], scale);
                    const seg_w = self.measureTextWidthForFont(font_id, raw_text[seg_start..seg_end], scale);
                    if (seg_w > 0.0) {
                        try out_cmds.append(allocator, .{
                            .rect = .{
                                .x = seg_x,
                                .y = base_y + @as(f32, @floatFromInt(line_idx)) * line_step + y_offset,
                                .width = seg_w,
                                .height = rect_h,
                                .color = color,
                            },
                        });
                    }
                }
            }
            if (nl) |pos| {
                line_start = pos + 1;
            } else {
                break;
            }
        }
    }

    /// Returns the focused textbox caret in window coordinates, independent of blink phase.
    /// Accounts for active inline IME preedit composition, password masking, alignment,
    /// multiline scrolling, and accumulated transforms.
    pub fn focusedCaretRect(self: *const UiTree) ?Rect {
        const idx = self.focused_node orelse return null;
        if (idx >= self.nodes.items.len) return null;
        const node = self.nodes.items[idx];
        if (!node.alive or node.disabled or node.kind != .textbox) return null;
        var ancestor: ?usize = idx;
        while (ancestor) |a| {
            if (!self.nodes.items[a].style.visible or self.nodes.items[a].disabled) return null;
            ancestor = self.nodes.items[a].parent;
        }
        const scale: f32 = if (self.ui_scale > 0) self.ui_scale else 1;
        const font_scale = self.resolveFontScale(node.style);
        const font = self.resolveFontId(node.style);
        const padding = node.style.resolvedPadding();
        const width = @max(0, (node.layout.width - padding.left - padding.right) * scale);
        const height = @max(0, (node.layout.height - padding.top - padding.bottom) * scale);
        const cursor = utf8Floor(node.text, self.text_cursor);
        const prefix = node.text[0..cursor];
        const preedit = self.preedit.slice();
        const suffix = node.text[cursor..];
        const preedit_caret_byte = if (preedit.len > 0) blk: {
            const sel = preeditSelectionCodepoints(preedit, self.preedit.selection_start, self.preedit.selection_len);
            break :blk utf8CodepointByteOffset(preedit, sel.caret_cp);
        } else 0;
        const preedit_before = preedit[0..preedit_caret_byte];
        const preedit_after = preedit[preedit_caret_byte..];

        var tail_width: f32 = 0.0;
        var line_width: f32 = 0.0;
        var lines: usize = 0;
        var current_line: usize = 0;
        if (node.mask_char != null) {
            tail_width = self.measureDisplayWidth(font, prefix, node.mask_char, font_scale) +
                self.measureDisplayWidth(font, preedit_before, node.mask_char, font_scale);
            line_width = tail_width +
                self.measureDisplayWidth(font, preedit_after, node.mask_char, font_scale) +
                self.measureDisplayWidth(font, suffix, node.mask_char, font_scale);
        } else {
            lines = std.mem.count(u8, prefix, "\n") + std.mem.count(u8, preedit, "\n") + std.mem.count(u8, suffix, "\n");
            current_line = std.mem.count(u8, prefix, "\n") + std.mem.count(u8, preedit_before, "\n");
            tail_width = if (std.mem.lastIndexOfScalar(u8, preedit_before, '\n')) |nl|
                self.measureTextWidthForFont(font, preedit_before[nl + 1 ..], font_scale)
            else blk: {
                const p_start = if (std.mem.lastIndexOfScalar(u8, prefix, '\n')) |nl| nl + 1 else 0;
                break :blk self.measureTextWidthForFont(font, prefix[p_start..], font_scale) +
                    self.measureTextWidthForFont(font, preedit_before, font_scale);
            };
            const after_width: f32 = if (std.mem.indexOfScalar(u8, preedit_after, '\n')) |nl|
                self.measureTextWidthForFont(font, preedit_after[0..nl], font_scale)
            else blk: {
                const s_end = std.mem.indexOfScalar(u8, suffix, '\n') orelse suffix.len;
                break :blk self.measureTextWidthForFont(font, preedit_after, font_scale) +
                    self.measureTextWidthForFont(font, suffix[0..s_end], font_scale);
            };
            line_width = tail_width + after_width;
        }
        const line_height = 8 * font_scale;
        const step = line_height * 1.25;
        const total_height = line_height + @as(f32, @floatFromInt(lines)) * step;
        const base_y = node.layout.y * scale + padding.top * scale + (if (lines > 0) -@max(0, total_height - height) else @max(0, (height - total_height) * 0.5));
        const caret_pad: f32 = if (tail_width <= 0.01) -scale else 0;
        const x_offset = switch (node.style.text_align) {
            .left => @min(tail_width + caret_pad, width),
            .center => @max(0, (width - line_width) * 0.5) + tail_width + caret_pad,
            .right => @max(0, width - line_width) + tail_width + caret_pad,
        };
        const transform = self.computeAccumulatedTransform(idx);
        return .{ .x = (node.layout.x * scale + padding.left * scale + x_offset) * transform.scale_x + transform.translate_x * scale, .y = (base_y + @as(f32, @floatFromInt(current_line)) * step) * transform.scale_y + transform.translate_y * scale, .width = @abs(1.5 * scale * transform.scale_x), .height = @abs(line_height * transform.scale_y) };
    }

    /// Emits draw commands for visible nodes, with portals ordered by layer.
    pub fn paint(self: *const UiTree, allocator: std.mem.Allocator, out_cmds: *std.ArrayList(graphics.DrawCommand)) !void {
        var portals: std.ArrayList(PortalEntry) = .empty;
        defer portals.deinit(allocator);
        var modal_portals: std.ArrayList(PortalEntry) = .empty;
        defer modal_portals.deinit(allocator);
        const non_modal_layers = [2]UiLayer{ .base, .overlay };
        const all_layers = [3]UiLayer{ .base, .overlay, .modal };
        const base_ctx = UiPaintContext{};

        for (non_modal_layers) |layer| {
            for (self.roots.items) |root_idx| {
                const root = &self.nodes.items[root_idx];
                if (!root.alive or !root.style.visible or root.style.layer != layer) continue;
                if (self.isRaisedOverModal(root_idx)) continue;
                try self.paintNode(allocator, root_idx, base_ctx, out_cmds, &portals);
            }
        }

        var pass_start: usize = 0;
        while (pass_start < portals.items.len) {
            const pass_end = portals.items.len;
            for (non_modal_layers) |layer| {
                var pi: usize = pass_start;
                while (pi < pass_end) : (pi += 1) {
                    const p = portals.items[pi];
                    const p_node = &self.nodes.items[p.idx];
                    if (!p_node.alive or !p_node.style.visible or p_node.style.layer != layer) continue;
                    try self.paintNode(allocator, p.idx, p.ctx, out_cmds, &portals);
                }
            }
            var mi: usize = pass_start;
            while (mi < pass_end) : (mi += 1) {
                const p = portals.items[mi];
                const p_node = &self.nodes.items[p.idx];
                if (p_node.alive and p_node.style.visible and p_node.style.layer == .modal) {
                    try modal_portals.append(allocator, p);
                }
            }
            pass_start = pass_end;
        }

        for (self.roots.items) |root_idx| {
            const root = &self.nodes.items[root_idx];
            if (!root.alive or !root.style.visible or root.style.layer != .modal) continue;
            try self.paintNode(allocator, root_idx, base_ctx, out_cmds, &modal_portals);
        }

        var m_start: usize = 0;
        while (m_start < modal_portals.items.len) {
            const m_end = modal_portals.items.len;
            for (all_layers) |layer| {
                var pi: usize = m_start;
                while (pi < m_end) : (pi += 1) {
                    const p = modal_portals.items[pi];
                    const p_node = &self.nodes.items[p.idx];
                    if (!p_node.alive or !p_node.style.visible or p_node.style.layer != layer) continue;
                    try self.paintNode(allocator, p.idx, p.ctx, out_cmds, &modal_portals);
                }
            }
            m_start = m_end;
        }

        // Popups owned by a modal (select menus, pickers) sit above it.
        var raised_portals: std.ArrayList(PortalEntry) = .empty;
        defer raised_portals.deinit(allocator);
        for (self.roots.items) |root_idx| {
            if (!self.nodes.items[root_idx].style.visible or !self.isRaisedOverModal(root_idx)) continue;
            try self.paintNode(allocator, root_idx, base_ctx, out_cmds, &raised_portals);
        }
        var r_i: usize = 0;
        while (r_i < raised_portals.items.len) : (r_i += 1) {
            const p = raised_portals.items[r_i];
            try self.paintNode(allocator, p.idx, p.ctx, out_cmds, &raised_portals);
        }
    }

    fn withOpacity(c: graphics.Color, opacity: f32) graphics.Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a * opacity };
    }

    fn paintNineSlice(
        allocator: std.mem.Allocator,
        rect: Rect,
        ns: NineSlice,
        reg: TextureRegion,
        tint: graphics.Color,
        out_cmds: *std.ArrayList(graphics.DrawCommand),
    ) !void {
        if (reg.texture_id == 0 or ns.tex_w <= 0 or ns.tex_h <= 0) return;
        const u_span = reg.u1 - reg.u0;
        const v_span = reg.v1 - reg.v0;
        const u_l = reg.u0 + u_span * (ns.left / ns.tex_w);
        const u_r = reg.u1 - u_span * (ns.right / ns.tex_w);
        const v_t = reg.v0 + v_span * (ns.top / ns.tex_h);
        const v_b = reg.v1 - v_span * (ns.bottom / ns.tex_h);

        const sum_x = ns.left + ns.right;
        const scale_x = if (sum_x > 0 and rect.width < sum_x) @max(@as(f32, 0.0), rect.width) / sum_x else 1.0;
        const l = ns.left * scale_x;
        const r = ns.right * scale_x;
        const sum_y = ns.top + ns.bottom;
        const scale_y = if (sum_y > 0 and rect.height < sum_y) @max(@as(f32, 0.0), rect.height) / sum_y else 1.0;
        const t = ns.top * scale_y;
        const b = ns.bottom * scale_y;

        const xs = [4]f32{ rect.x, rect.x + l, rect.x + @max(l, rect.width - r), rect.x + rect.width };
        const ys = [4]f32{ rect.y, rect.y + t, rect.y + @max(t, rect.height - b), rect.y + rect.height };
        const us = [4]f32{ reg.u0, u_l, u_r, reg.u1 };
        const vs = [4]f32{ reg.v0, v_t, v_b, reg.v1 };

        for (0..3) |row| {
            const h = ys[row + 1] - ys[row];
            if (h <= 0) continue;
            for (0..3) |col| {
                const w = xs[col + 1] - xs[col];
                if (w <= 0) continue;
                try out_cmds.append(allocator, .{
                    .image = .{
                        .x = xs[col],
                        .y = ys[row],
                        .width = w,
                        .height = h,
                        .texture_id = reg.texture_id,
                        .u0 = us[col],
                        .v0 = vs[row],
                        .u1 = us[col + 1],
                        .v1 = vs[row + 1],
                        .tint = tint,
                    },
                });
            }
        }
    }

    fn paintNode(
        self: *const UiTree,
        allocator: std.mem.Allocator,
        idx: usize,
        ctx: UiPaintContext,
        out_cmds: *std.ArrayList(graphics.DrawCommand),
        portals: *std.ArrayList(PortalEntry),
    ) !void {
        const node = &self.nodes.items[idx];
        if (!node.alive or !node.style.visible) return;

        const eff_opacity = std.math.clamp(ctx.opacity * node.style.opacity, 0.0, 1.0);
        if (eff_opacity <= 0.0) return;

        const ui_s: f32 = if (self.ui_scale > 0.0 and self.ui_scale != 1.0) self.ui_scale else 1.0;
        const tr = node.style.transform;
        const cx = node.layout.x + node.layout.width * 0.5;
        const cy = node.layout.y + node.layout.height * 0.5;
        const local_tx = cx * (1.0 - tr.scale_x) + tr.translate_x;
        const local_ty = cy * (1.0 - tr.scale_y) + tr.translate_y;
        const eff_sx = ctx.transform.scale_x * tr.scale_x;
        const eff_sy = ctx.transform.scale_y * tr.scale_y;
        const eff_tx = ctx.transform.translate_x + local_tx * ctx.transform.scale_x;
        const eff_ty = ctx.transform.translate_y + local_ty * ctx.transform.scale_y;
        const press_dy: f32 = if (node.pressed and !node.disabled) node.style.pressed_offset_y else 0.0;
        const draw_rect = Rect{
            .x = (node.layout.x * eff_sx + eff_tx) * ui_s,
            .y = (node.layout.y * eff_sy + eff_ty + press_dy * eff_sy) * ui_s,
            .width = node.layout.width * eff_sx * ui_s,
            .height = node.layout.height * eff_sy * ui_s,
        };

        var skip_default_chrome = false;
        if (self.paint_hook) |ph| {
            if (self.idOf(idx)) |nid| {
                skip_default_chrome = try ph(self.hook_ctx, allocator, self, nid, draw_rect, out_cmds);
            }
        }

        if (!skip_default_chrome) {
            const scaled_radii = [4]f32{
                node.style.corner_radii[0] * ui_s,
                node.style.corner_radii[1] * ui_s,
                node.style.corner_radii[2] * ui_s,
                node.style.corner_radii[3] * ui_s,
            };
            const scaled_radii_y: ?[4]f32 = if (node.style.corner_radii_y) |r| .{ r[0] * ui_s, r[1] * ui_s, r[2] * ui_s, r[3] * ui_s } else null;
            const scaled_borders = [4]f32{
                node.style.border_widths[0] * ui_s,
                node.style.border_widths[1] * ui_s,
                node.style.border_widths[2] * ui_s,
                node.style.border_widths[3] * ui_s,
            };
            if (node.style.shadow) |sh| {
                const sh_ox = sh.offset_x * ui_s;
                const sh_oy = sh.offset_y * ui_s;
                const sh_sp = sh.spread * ui_s;
                try out_cmds.append(allocator, .{
                    .rounded_rect = .{
                        .x = draw_rect.x + sh_ox - sh_sp,
                        .y = draw_rect.y + sh_oy - sh_sp,
                        .width = draw_rect.width + sh_sp * 2.0,
                        .height = draw_rect.height + sh_sp * 2.0,
                        .color = withOpacity(sh.color, eff_opacity),
                        .corner_radii = scaled_radii,
                        .corner_radii_y = scaled_radii_y,
                    },
                });
            }

            const has_rounded_or_border = (node.style.corner_radii[0] > 0 or node.style.corner_radii[1] > 0 or
                node.style.corner_radii[2] > 0 or node.style.corner_radii[3] > 0 or
                node.style.border_widths[0] > 0 or node.style.border_widths[1] > 0 or
                node.style.border_widths[2] > 0 or node.style.border_widths[3] > 0);

            const base_bg = if (node.disabled)
                (node.style.disabled_bg_color orelse node.style.bg_color)
            else if (node.pressed)
                (node.style.pressed_bg_color orelse node.style.hover_bg_color orelse node.style.bg_color)
            else if (node.hovered)
                (node.style.hover_bg_color orelse node.style.bg_color)
            else
                node.style.bg_color;

            const base_border = if (node.disabled)
                (node.style.disabled_border_color orelse node.style.border_color)
            else if (node.pressed)
                (node.style.pressed_border_color orelse node.style.hover_border_color orelse node.style.border_color)
            else if (node.hovered)
                (node.style.hover_border_color orelse node.style.border_color)
            else
                node.style.border_color;

            const effective_bg = withOpacity(base_bg, eff_opacity);
            const effective_border = withOpacity(base_border, eff_opacity);
            const effective_text = withOpacity(if (node.disabled) (node.style.disabled_text_color orelse node.style.text_color) else node.style.text_color, eff_opacity);

            if (node.style.nine_slice != null and node.style.texture_region != null) {
                try paintNineSlice(allocator, draw_rect, node.style.nine_slice.?, node.style.texture_region.?, withOpacity(.{ .r = 1, .g = 1, .b = 1, .a = 1 }, eff_opacity), out_cmds);
            } else if (has_rounded_or_border) {
                try out_cmds.append(allocator, .{
                    .rounded_rect = .{
                        .x = draw_rect.x,
                        .y = draw_rect.y,
                        .width = draw_rect.width,
                        .height = draw_rect.height,
                        .color = effective_bg,
                        .border_color = effective_border,
                        .border_widths = scaled_borders,
                        .corner_radii = scaled_radii,
                        .corner_radii_y = scaled_radii_y,
                        .material_id = node.style.material_id,
                        .material_params = node.style.material_params,
                        .material_tint = node.style.material_tint,
                    },
                });
            } else if (effective_bg.a > 0.0) {
                try out_cmds.append(allocator, .{
                    .rect = .{
                        .x = draw_rect.x,
                        .y = draw_rect.y,
                        .width = draw_rect.width,
                        .height = draw_rect.height,
                        .color = effective_bg,
                        .material_id = node.style.material_id,
                        .material_params = node.style.material_params,
                        .material_tint = node.style.material_tint,
                    },
                });
            }

            switch (node.paint_extra) {
                .none => {},
                .gradient => |gr| {
                    var eff_stops = gr.stops;
                    for (&eff_stops) |*st| {
                        st.* = withOpacity(st.*, eff_opacity);
                    }
                    try out_cmds.append(allocator, .{
                        .gradient_rect = .{
                            .x = draw_rect.x,
                            .y = draw_rect.y,
                            .width = draw_rect.width,
                            .height = draw_rect.height,
                            .kind = gr.kind,
                            .stops = eff_stops,
                            .corner_radii = scaled_radii,
                            .corner_radii_y = scaled_radii_y,
                        },
                    });
                },
                .color_wheel => |cw| {
                    const sz = @min(draw_rect.width, draw_rect.height);
                    try out_cmds.append(allocator, .{
                        .color_wheel = .{
                            .x = draw_rect.x + (draw_rect.width - sz) * 0.5,
                            .y = draw_rect.y + (draw_rect.height - sz) * 0.5,
                            .size = sz,
                            .hue_deg = cw.hue_deg,
                            .ring_width = cw.ring_width * ui_s,
                        },
                    });
                },
                .icon => |ic| {
                    const ic_size = ic.size * ui_s;
                    if (ic.shape) |shape| {
                        const left = draw_rect.x + (draw_rect.width - ic_size) * 0.5;
                        const top = draw_rect.y + (draw_rect.height - ic_size) * 0.5;
                        try shape.paint(shape.context, left, top, ic_size, withOpacity(ic.color, eff_opacity), out_cmds, allocator);
                    } else try out_cmds.append(allocator, .{
                        .icon = .{
                            .x = draw_rect.x + (draw_rect.width - ic_size) * 0.5,
                            .y = draw_rect.y + (draw_rect.height - ic_size) * 0.5,
                            .size = ic_size,
                            .kind = ic.kind,
                            .color = withOpacity(ic.color, eff_opacity),
                        },
                    });
                },
                .image => |im| {
                    if (im.texture_id != 0) {
                        const tex_w = if (im.width > 0) im.width * ui_s else draw_rect.width;
                        const tex_h = if (im.height > 0) im.height * ui_s else draw_rect.height;
                        const fitted = material.computeImageFitRect(draw_rect, tex_w, tex_h, im.fit);
                        if (im.fit == .cover) {
                            try out_cmds.append(allocator, .{
                                .clip_push = .{
                                    .x = draw_rect.x,
                                    .y = draw_rect.y,
                                    .width = draw_rect.width,
                                    .height = draw_rect.height,
                                },
                            });
                        }
                        try out_cmds.append(allocator, .{
                            .image = .{
                                .x = fitted.x,
                                .y = fitted.y,
                                .width = fitted.width,
                                .height = fitted.height,
                                .texture_id = im.texture_id,
                                .u0 = im.u0,
                                .v0 = im.v0,
                                .u1 = im.u1,
                                .v1 = im.v1,
                                .tint = withOpacity(im.tint, eff_opacity),
                                .material_id = node.style.material_id,
                                .material_params = node.style.material_params,
                                .material_tint = node.style.material_tint,
                            },
                        });
                        if (im.fit == .cover) {
                            try out_cmds.append(allocator, .{ .clip_pop = {} });
                        }
                    }
                },
                .viewport => |vp| {
                    if (vp.texture_id != 0) {
                        try out_cmds.append(allocator, .{
                            .image = .{
                                .x = draw_rect.x,
                                .y = draw_rect.y,
                                .width = draw_rect.width,
                                .height = draw_rect.height,
                                .texture_id = vp.texture_id,
                                .u0 = vp.u0,
                                .v0 = vp.v0,
                                .u1 = vp.u1,
                                .v1 = vp.v1,
                            },
                        });
                    }
                },
            }
            if (node.on_render) |cb| {
                try cb(node.on_render_ctx, draw_rect, out_cmds, allocator);
            }

            const effective_font_id: u64 = self.resolveFontId(node.style);
            const has_preedit = node.kind == .textbox and self.focused_node == idx and node.focused and !node.disabled and self.preedit.len > 0 and !node.rich_text;
            const preedit_slice = if (has_preedit) self.preedit.slice() else "";
            const preedit_cur_pos = if (has_preedit) utf8Floor(node.text, self.text_cursor) else 0;

            const clip_text = (node.kind == .textbox or node.scrollable) and (node.text.len > 0 or has_preedit or (node.kind == .textbox and node.focused));
            if (clip_text) {
                try out_cmds.append(allocator, .{
                    .clip_push = .{
                        .x = draw_rect.x,
                        .y = draw_rect.y,
                        .width = draw_rect.width,
                        .height = draw_rect.height,
                    },
                });
            }

            const s_txt = self.resolveFontScale(node.style);
            const line_h_txt = 8.0 * s_txt;
            const line_step_txt = line_h_txt * 1.25;
            var nl_count: usize = 0;
            if (node.mask_char == null) {
                for (node.text) |ch| {
                    if (ch == '\n') nl_count += 1;
                }
                if (has_preedit) {
                    for (preedit_slice) |ch| {
                        if (ch == '\n') nl_count += 1;
                    }
                }
            }
            const pad_txt = node.style.resolvedPadding();
            const rich_width = node.layout.width - pad_txt.left - pad_txt.right;
            const total_txt_h = if (node.rich_text) RichTextFlow.measure(self, idx, rich_width)[1] * ui_s else line_h_txt + @as(f32, @floatFromInt(nl_count)) * line_step_txt;
            const pad_txt_left = pad_txt.left * ui_s;
            const pad_txt_top = pad_txt.top * ui_s;
            const inner_w_txt = @max(@as(f32, 0.0), (node.layout.width - pad_txt.left - pad_txt.right) * ui_s);
            const inner_h_txt = @max(@as(f32, 0.0), (node.layout.height - pad_txt.top - pad_txt.bottom) * ui_s);
            const auto_scroll_y: f32 = if (node.kind == .textbox and total_txt_h > inner_h_txt) total_txt_h - inner_h_txt else 0.0;
            const base_tx_y = if (node.kind == .textbox and nl_count > 0)
                node.layout.y * ui_s + pad_txt_top - auto_scroll_y
            else
                node.layout.y * ui_s + pad_txt_top + @max(@as(f32, 0.0), (inner_h_txt - total_txt_h) * 0.5);

            if (node.kind == .textbox and node.selected and node.text.len > 0 and !has_preedit) {
                const all = TextRange{ .start = 0, .end = node.text.len };
                const range = if (self.focused_node == idx) self.selectionRange() orelse all else all;
                var line_it = std.mem.splitScalar(u8, node.text, '\n');
                var li: usize = 0;
                var line_start: usize = 0;
                while (line_it.next()) |line_str| : (li += 1) {
                    defer line_start += line_str.len + 1;
                    const from = @max(range.start, line_start);
                    const to = @min(range.end, line_start + line_str.len);
                    if (from >= to) continue;
                    const lw = self.measureDisplayWidth(effective_font_id, line_str, node.mask_char, s_txt);
                    const x0 = self.measureDisplayWidth(effective_font_id, line_str[0 .. from - line_start], node.mask_char, s_txt);
                    const x1 = self.measureDisplayWidth(effective_font_id, line_str[0 .. to - line_start], node.mask_char, s_txt);
                    const sel_x = switch (node.style.text_align) {
                        .left => draw_rect.x + pad_txt_left,
                        .center => draw_rect.x + pad_txt_left + @max(@as(f32, 0.0), (inner_w_txt - lw) * 0.5),
                        .right => draw_rect.x + pad_txt_left + @max(@as(f32, 0.0), inner_w_txt - lw),
                    };
                    const ly = base_tx_y + @as(f32, @floatFromInt(li)) * line_step_txt;
                    try out_cmds.append(allocator, .{
                        .rect = .{
                            .x = sel_x + @min(x0, inner_w_txt),
                            .y = ly,
                            .width = @max(@as(f32, 0.0), @min(x1 + 2.0, inner_w_txt) - x0),
                            .height = line_h_txt,
                            .color = withOpacity(node.style.selection_color orelse .{ .r = 0.18, .g = 0.45, .b = 0.85, .a = 0.45 }, eff_opacity),
                        },
                    });
                }
            }

            var caret_scale = s_txt;
            var composed_raw_text: ?[]const u8 = null;
            var composed_caret_byte: usize = 0;

            if (node.text.len > 0 or has_preedit) {
                if (node.rich_text) {
                    var flow = RichTextFlow.init(self, idx, rich_width);
                    while (flow.next()) |item| {
                        const ix = draw_rect.x + pad_txt_left + item.x;
                        const iy = base_tx_y + item.y;
                        switch (item.span) {
                            // A node paints itself, and `next` never returns a line break.
                            .node, .line_break => {},
                            .text => |t| try out_cmds.append(allocator, .{
                                .text = .{
                                    .x = ix,
                                    .y = iy,
                                    .content = t.slice,
                                    .color = if (t.color) |color| withOpacity(color, eff_opacity) else effective_text,
                                    .scale = s_txt,
                                    .align_mode = .left,
                                    .box_width = 0,
                                    .font_id = effective_font_id,
                                },
                            }),
                            .icon => |name| try out_cmds.append(allocator, .{
                                .icon = .{ .x = ix, .y = iy, .size = item.height, .kind = inlineIcon(name), .color = effective_text },
                            }),
                            .image => |image| try out_cmds.append(allocator, .{
                                .image = .{
                                    .x = ix,
                                    .y = iy,
                                    .width = item.width,
                                    .height = item.height,
                                    .texture_id = image.texture_id,
                                    .tint = withOpacity(.{ .r = 1, .g = 1, .b = 1, .a = 1 }, eff_opacity),
                                },
                            }),
                        }
                    }
                } else {
                    const prefix = if (has_preedit) node.text[0..preedit_cur_pos] else node.text;
                    const suffix = if (has_preedit) node.text[preedit_cur_pos..] else "";
                    const raw_text: []const u8 = if (node.mask_char) |mc| blk: {
                        const cp_count = if (has_preedit)
                            (std.unicode.utf8CountCodepoints(prefix) catch prefix.len) +
                                (std.unicode.utf8CountCodepoints(preedit_slice) catch preedit_slice.len) +
                                (std.unicode.utf8CountCodepoints(suffix) catch suffix.len)
                        else
                            (std.unicode.utf8CountCodepoints(node.text) catch node.text.len);
                        const m_buf = try allocator.alloc(u8, cp_count);
                        @memset(m_buf, mc);
                        break :blk m_buf;
                    } else if (has_preedit)
                        try std.mem.concat(allocator, u8, &.{ prefix, preedit_slice, suffix })
                    else
                        node.text;

                    var eff_scale = s_txt;
                    var display_text = raw_text;
                    var visible_raw_len = raw_text.len;
                    if (inner_w_txt > 8.0) {
                        const full_w = self.measureTextWidthForFont(effective_font_id, raw_text, eff_scale);
                        if (full_w > inner_w_txt) {
                            switch (node.style.text_overflow) {
                                .shrink_to_fit => {
                                    eff_scale = @max(@as(f32, 0.75), eff_scale * (inner_w_txt / full_w));
                                },
                                .ellipsis => {
                                    const ell_w = self.measureTextWidthForFont(effective_font_id, "...", eff_scale);
                                    var cut = raw_text.len;
                                    while (cut > 0 and self.measureTextWidthForFont(effective_font_id, raw_text[0..cut], eff_scale) + ell_w > inner_w_txt) {
                                        cut = utf8Floor(raw_text, cut - 1);
                                    }
                                    visible_raw_len = cut;
                                    display_text = try std.fmt.allocPrint(allocator, "{s}...", .{raw_text[0..cut]});
                                },
                                else => {},
                            }
                        }
                    }
                    caret_scale = eff_scale;

                    var preedit_start_byte: usize = 0;
                    var preedit_end_byte: usize = 0;
                    var sel_start_byte: usize = 0;
                    var sel_end_byte: usize = 0;
                    if (has_preedit) {
                        const sel = preeditSelectionCodepoints(preedit_slice, self.preedit.selection_start, self.preedit.selection_len);
                        if (node.mask_char != null) {
                            const prefix_cp = std.unicode.utf8CountCodepoints(prefix) catch prefix.len;
                            const preedit_cp = std.unicode.utf8CountCodepoints(preedit_slice) catch preedit_slice.len;
                            preedit_start_byte = prefix_cp;
                            preedit_end_byte = prefix_cp + preedit_cp;
                            sel_start_byte = preedit_start_byte + sel.sel_start_cp;
                            sel_end_byte = preedit_start_byte + sel.sel_end_cp;
                            composed_caret_byte = preedit_start_byte + sel.caret_cp;
                        } else {
                            preedit_start_byte = prefix.len;
                            preedit_end_byte = prefix.len + preedit_slice.len;
                            sel_start_byte = preedit_start_byte + utf8CodepointByteOffset(preedit_slice, sel.sel_start_cp);
                            sel_end_byte = preedit_start_byte + utf8CodepointByteOffset(preedit_slice, sel.sel_end_cp);
                            composed_caret_byte = preedit_start_byte + utf8CodepointByteOffset(preedit_slice, sel.caret_cp);
                        }
                        composed_raw_text = raw_text;

                        const eff_line_h = 8.0 * eff_scale;
                        const eff_line_step = eff_line_h * 1.25;
                        const vis_sel_start = @min(sel_start_byte, visible_raw_len);
                        const vis_sel_end = @min(sel_end_byte, visible_raw_len);
                        if (vis_sel_end > vis_sel_start) {
                            try self.paintTextRangeRects(
                                allocator,
                                out_cmds,
                                raw_text,
                                vis_sel_start,
                                vis_sel_end,
                                node.style.text_align,
                                draw_rect.x + pad_txt_left,
                                inner_w_txt,
                                base_tx_y,
                                eff_line_step,
                                0.0,
                                eff_line_h,
                                effective_font_id,
                                eff_scale,
                                withOpacity(.{ .r = 0.25, .g = 0.55, .b = 0.95, .a = 0.35 }, eff_opacity),
                            );
                        }
                    }

                    if (node.style.text_shadow) |tsh| {
                        try out_cmds.append(allocator, .{
                            .text = .{
                                .x = draw_rect.x + pad_txt_left + tsh.offset_x * ui_s,
                                .y = base_tx_y + tsh.offset_y * ui_s,
                                .content = display_text,
                                .color = withOpacity(tsh.color, eff_opacity),
                                .scale = eff_scale,
                                .align_mode = switch (node.style.text_align) {
                                    .left => .left,
                                    .center => .center,
                                    .right => .right,
                                },
                                .box_width = inner_w_txt,
                                .font_id = effective_font_id,
                            },
                        });
                    }

                    try out_cmds.append(allocator, .{
                        .text = .{
                            .x = draw_rect.x + pad_txt_left,
                            .y = base_tx_y,
                            .content = display_text,
                            .color = effective_text,
                            .scale = eff_scale,
                            .align_mode = switch (node.style.text_align) {
                                .left => .left,
                                .center => .center,
                                .right => .right,
                            },
                            .box_width = inner_w_txt,
                            .font_id = effective_font_id,
                        },
                    });

                    if (has_preedit) {
                        const eff_line_h = 8.0 * eff_scale;
                        const eff_line_step = eff_line_h * 1.25;
                        const vis_pre_start = @min(preedit_start_byte, visible_raw_len);
                        const vis_pre_end = @min(preedit_end_byte, visible_raw_len);
                        if (vis_pre_end > vis_pre_start) {
                            try self.paintTextRangeRects(
                                allocator,
                                out_cmds,
                                raw_text,
                                vis_pre_start,
                                vis_pre_end,
                                node.style.text_align,
                                draw_rect.x + pad_txt_left,
                                inner_w_txt,
                                base_tx_y,
                                eff_line_step,
                                eff_line_h,
                                @max(@as(f32, 1.0), 1.0 * ui_s),
                                effective_font_id,
                                eff_scale,
                                withOpacity(node.style.text_color, eff_opacity * 0.85),
                            );
                        }
                    }
                }
            } else if (node.kind == .textbox and node.placeholder.len > 0) {
                try out_cmds.append(allocator, .{
                    .text = .{
                        .x = node.layout.x * ui_s + pad_txt_left,
                        .y = base_tx_y,
                        .content = node.placeholder,
                        .color = .{
                            .r = node.style.text_color.r,
                            .g = node.style.text_color.g,
                            .b = node.style.text_color.b,
                            .a = node.style.text_color.a * 0.45,
                        },
                        .scale = s_txt,
                        .align_mode = switch (node.style.text_align) {
                            .left => .left,
                            .center => .center,
                            .right => .right,
                        },
                        .box_width = inner_w_txt,
                        .font_id = effective_font_id,
                    },
                });
            }

            // Draw blinking text caret at the composed cursor for focused `.textbox` nodes.
            if (node.kind == .textbox and node.focused and !node.disabled and self.caret_phase < 0.55) {
                const eff_line_h = 8.0 * caret_scale;
                const eff_line_step = eff_line_h * 1.25;
                var cur_line: usize = 0;
                var full_line_w: f32 = 0.0;
                var tail_w: f32 = 0.0;
                if (composed_raw_text) |raw| {
                    const cpos = @min(composed_caret_byte, raw.len);
                    const cprefix = raw[0..cpos];
                    for (cprefix) |ch| {
                        if (ch == '\n') cur_line += 1;
                    }
                    const last_nl = std.mem.lastIndexOfScalar(u8, cprefix, '\n');
                    const line_start = if (last_nl) |nl| nl + 1 else 0;
                    const line_end = std.mem.indexOfScalarPos(u8, raw, cpos, '\n') orelse raw.len;
                    full_line_w = self.measureTextWidthForFont(effective_font_id, raw[line_start..line_end], caret_scale);
                    tail_w = self.measureTextWidthForFont(effective_font_id, cprefix[line_start..], caret_scale);
                } else {
                    const cur_pos = utf8Floor(node.text, self.text_cursor);
                    const prefix = node.text[0..cur_pos];
                    if (node.mask_char == null) {
                        for (prefix) |ch| {
                            if (ch == '\n') cur_line += 1;
                        }
                    }
                    const last_nl = if (node.mask_char == null) std.mem.lastIndexOfScalar(u8, prefix, '\n') else null;
                    const line_start = if (last_nl) |nl| nl + 1 else 0;
                    const line_end = if (node.mask_char == null) (std.mem.indexOfScalarPos(u8, node.text, cur_pos, '\n') orelse node.text.len) else node.text.len;
                    full_line_w = self.measureDisplayWidth(effective_font_id, node.text[line_start..line_end], node.mask_char, caret_scale);
                    tail_w = self.measureDisplayWidth(effective_font_id, prefix[line_start..], node.mask_char, caret_scale);
                }
                const caret_pad: f32 = if (tail_w <= 0.01) -1.0 * ui_s else 0.0;
                const caret_x = switch (node.style.text_align) {
                    .left => draw_rect.x + pad_txt_left + @min(tail_w + caret_pad, inner_w_txt),
                    .center => draw_rect.x + pad_txt_left + @max(@as(f32, 0.0), (inner_w_txt - full_line_w) * 0.5) + tail_w + caret_pad,
                    .right => draw_rect.x + pad_txt_left + @max(@as(f32, 0.0), inner_w_txt - full_line_w) + tail_w + caret_pad,
                };
                const caret_y = base_tx_y + @as(f32, @floatFromInt(cur_line)) * eff_line_step;
                try out_cmds.append(allocator, .{
                    .rect = .{
                        .x = caret_x,
                        .y = caret_y,
                        .width = 1.5 * ui_s,
                        .height = eff_line_h,
                        .color = withOpacity(node.style.caret_color orelse node.style.text_color, eff_opacity),
                    },
                });
            }

            if (clip_text) {
                try out_cmds.append(allocator, .{ .clip_pop = {} });
            }

            if (node.focused and node.focus_visible) {
                const ring_off = 1.0 * ui_s;
                const ring_bw = 2.0 * ui_s;
                try out_cmds.append(allocator, .{
                    .rounded_rect = .{
                        .x = draw_rect.x - ring_off,
                        .y = draw_rect.y - ring_off,
                        .width = draw_rect.width + ring_off * 2.0,
                        .height = draw_rect.height + ring_off * 2.0,
                        .color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                        .border_color = self.focus_ring_override orelse node.style.focus_ring_color,
                        .border_widths = .{ ring_bw, ring_bw, ring_bw, ring_bw },
                        .corner_radii = scaled_radii,
                        .corner_radii_y = scaled_radii_y,
                    },
                });
            }
        } // end if (!skip_default_chrome)

        const clips = (node.style.clip_children or node.scrollable or node.kind == .virtual_list) and node.children.items.len > 0;
        if (clips) {
            try out_cmds.append(allocator, .{
                .clip_push = .{
                    .x = draw_rect.x,
                    .y = draw_rect.y,
                    .width = draw_rect.width,
                    .height = draw_rect.height,
                },
            });
        }
        const child_ctx = UiPaintContext{
            .transform = .{
                .translate_x = eff_tx,
                .translate_y = eff_ty,
                .scale_x = eff_sx,
                .scale_y = eff_sy,
            },
            .opacity = eff_opacity,
            .clip = ctx.clip,
        };
        for (node.children.items) |c_idx| {
            const child_style = &self.nodes.items[c_idx].style;
            if (child_style.escapesParent()) {
                var portal_ctx = child_ctx;
                if (child_style.position == .fixed) portal_ctx.transform = .{};
                try portals.append(allocator, .{ .idx = c_idx, .ctx = portal_ctx });
                continue;
            }
            try self.paintNode(allocator, c_idx, child_ctx, out_cmds, portals);
        }
        if (clips) {
            try out_cmds.append(allocator, .{ .clip_pop = {} });
        }
        if (!skip_default_chrome and (node.scrollable or node.kind == .virtual_list) and node.content_height > node.layout.height + 1.0 and node.layout.height > 8.0) {
            const track_w: f32 = 6.0 * ui_s;
            const track_pad: f32 = 2.0 * ui_s;
            const track_r: f32 = 3.0 * ui_s;
            const track_x = draw_rect.x + draw_rect.width - track_w - track_pad;
            const track_y = draw_rect.y + track_pad;
            const track_h = draw_rect.height - track_pad * 2.0;
            const ratio = std.math.clamp(node.layout.height / node.content_height, 0.08, 1.0);
            const thumb_h = @max(@as(f32, 14.0) * ui_s, track_h * ratio);
            const max_scroll = @max(@as(f32, 1.0), node.content_height - node.layout.height);
            const scroll_t = std.math.clamp(node.scroll_y / max_scroll, 0.0, 1.0);
            const thumb_y = track_y + (track_h - thumb_h) * scroll_t;
            try out_cmds.append(allocator, .{ .rounded_rect = .{
                .x = track_x,
                .y = track_y,
                .width = track_w,
                .height = track_h,
                .color = withOpacity(.{ .r = 0.05, .g = 0.07, .b = 0.10, .a = 0.55 }, eff_opacity),
                .corner_radii = .{ track_r, track_r, track_r, track_r },
            } });
            try out_cmds.append(allocator, .{ .rounded_rect = .{
                .x = track_x,
                .y = thumb_y,
                .width = track_w,
                .height = thumb_h,
                .color = withOpacity(.{ .r = 0.42, .g = 0.55, .b = 0.72, .a = 0.85 }, eff_opacity),
                .corner_radii = .{ track_r, track_r, track_r, track_r },
            } });
        }
    }

    /// Emits debug bounding boxes for all visible nodes, highlighting hovered and focused nodes.
    pub fn paintInspector(self: *const UiTree, allocator: std.mem.Allocator, out_cmds: *std.ArrayList(graphics.DrawCommand)) !void {
        const ui_s: f32 = if (self.ui_scale > 0.0 and self.ui_scale != 1.0) self.ui_scale else 1.0;
        const bw = 1.0 * ui_s;
        for (self.nodes.items, 0..) |node, idx| {
            if (!node.alive or !self.isEffectivelyVisible(idx)) continue;
            const col: graphics.Color = if (self.focused_node == idx)
                .{ .r = 1.0, .g = 0.75, .b = 0.2, .a = 0.9 }
            else if (self.hovered_node == idx)
                .{ .r = 0.2, .g = 0.85, .b = 1.0, .a = 0.9 }
            else
                .{ .r = 0.4, .g = 0.6, .b = 0.9, .a = 0.35 };
            try out_cmds.append(allocator, .{
                .rounded_rect = .{
                    .x = node.layout.x * ui_s,
                    .y = node.layout.y * ui_s,
                    .width = node.layout.width * ui_s,
                    .height = node.layout.height * ui_s,
                    .color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                    .border_color = col,
                    .border_widths = .{ bw, bw, bw, bw },
                },
            });
        }
    }
};

/// Returns the canonical `UiTree` owned by `UiRuntime` (or a standalone `UiTree` resource if present).
pub fn treeOf(app: *engine.App) ?*UiTree {
    if (app.resources.get(runtime.UiRuntime)) |rt| return &rt.tree;
    return app.resources.get(UiTree);
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    try app.resources.insert(runtime.UiRuntime, runtime.UiRuntime.init(app.allocator));
    errdefer _ = app.resources.remove(runtime.UiRuntime);
    const rt = app.resources.get(runtime.UiRuntime).?;
    rt.bindTreeHooks();

    try app.services.register(.{
        .capability = "engine.ui.tree",
        .major_version = 1,
        .provider_id = "official.ui.core",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = &rt.tree,
        .api_size = @sizeOf(UiTree),
    });

    try app.services.register(.{
        .capability = "engine.ui.runtime",
        .major_version = 1,
        .provider_id = "official.ui.core",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = rt,
        .api_size = @sizeOf(runtime.UiRuntime),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(runtime.UiRuntime);
}

/// Returns the `official.ui.core` module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.ui.core",
            .version = "0.4.1",
            .provides_capabilities = &.{ "engine.ui.tree/1", "engine.ui.runtime/1" },
            .required_capabilities = &.{"engine.graphics.device/1"},
        },
        .build = buildModule,
        .stop = stopModule,
    };
}
