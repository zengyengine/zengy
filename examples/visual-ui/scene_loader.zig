//! Data-driven JSON scene loader for `examples/visual-ui`.
//!
//! Parses embedded `.json` scene manifests and instantiates retained `UiTree` subtrees,
//! theme presets, optional `ui_markup` blocks, and external behavior/canvas hooks.

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_markup = @import("ui_markup");

pub const SCENE_COUNT = 8;

pub const scene_sources = [SCENE_COUNT][]const u8{
    @embedFile("scenes/01_inventory_catalog.json"),
    @embedFile("scenes/02_layout_gallery.json"),
    @embedFile("scenes/03_canvas_charts.json"),
    @embedFile("scenes/04_behaviors_custom.json"),
    @embedFile("scenes/05_themes_states.json"),
    @embedFile("scenes/06_typography_markup.json"),
    @embedFile("scenes/07_transitions_router.json"),
    @embedFile("scenes/08_surfaces_a11y.json"),
};

pub const JsonStyle = struct {
    position: ?[]const u8 = null,
    direction: ?[]const u8 = null,
    layout_mode: ?[]const u8 = null,
    flex_wrap: ?[]const u8 = null,
    align_items: ?[]const u8 = null,
    justify_content: ?[]const u8 = null,
    pointer_events: ?[]const u8 = null,
    text_align: ?[]const u8 = null,
    text_overflow: ?[]const u8 = null,
    left: ?f32 = null,
    top: ?f32 = null,
    width: ?f32 = null,
    height: ?f32 = null,
    min_height: ?f32 = null,
    padding: ?f32 = null,
    gap: ?f32 = null,
    font_scale: ?f32 = null,
    corner_radius: ?f32 = null,
    radial_radius: ?f32 = null,
    grid_columns: ?u16 = null,
    grid_cell_w: ?f32 = null,
    grid_cell_h: ?f32 = null,
    col_span: ?u16 = null,
    row_span: ?u16 = null,
    visible: ?bool = null,
    shadow: bool = false,
    text_shadow: bool = false,
    transparent: bool = false,
    inset: bool = false,
    accent: bool = false,
};

pub const JsonNode = struct {
    id: []const u8,
    kind: []const u8,
    text: ?[]const u8 = null,
    action: ?[]const u8 = null,
    markup: ?[]const u8 = null,
    on_render: ?[]const u8 = null,
    behavior: ?[]const u8 = null,
    mask_char: ?[]const u8 = null,
    focusable: bool = false,
    disabled: bool = false,
    scrollable: bool = false,
    rich_text: bool = false,
    style: JsonStyle = .{},
    children: []const JsonNode = &.{},
};

pub const JsonScene = struct {
    id: []const u8,
    title: []const u8,
    subtitle: []const u8 = "",
    how_to_test: []const u8 = "",
    theme: []const u8 = "dark",
    nodes: []const JsonNode = &.{},
};

pub const Hooks = struct {
    canvas_cb: ?ui_core.CustomRenderFn = null,
    canvas_ctx: ?*anyopaque = null,
    attach_behavior: ?*const fn (ctx: ?*anyopaque, node_idx: usize, tag: []const u8) anyerror!void = null,
    behavior_ctx: ?*anyopaque = null,
};

pub fn resolveTheme(name: []const u8) ui_core.theme.UiTheme {
    if (std.mem.eql(u8, name, "light")) return ui_core.theme.UiTheme.light();
    if (std.mem.eql(u8, name, "high_contrast")) return ui_core.theme.UiTheme.highContrast();
    return ui_core.theme.UiTheme.dark();
}

fn buildStyle(s: JsonStyle, kind: ui_core.NodeKind, th: ui_core.theme.UiTheme) ui_core.UiStyle {
    var out: ui_core.UiStyle = .{};
    if (kind == .panel) {
        th.applyPanelStyle(&out);
        if (s.inset) out.bg_color = th.bg_inset;
    } else if (kind == .button) {
        out.bg_color = th.bg_inset;
        out.hover_bg_color = th.bg_surface;
        out.pressed_bg_color = th.accent;
        out.pressed_offset_y = 1.5;
        out.border_color = th.border;
        out.hover_border_color = th.accent_hover;
        out.border_widths = .{ 1, 1, 1, 1 };
        out.text_color = th.text_primary;
        if (s.accent) {
            th.applyButtonStyle(&out);
            out.hover_border_color = th.accent_hover;
            out.pressed_offset_y = 1.5;
        }
    } else {
        out.bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
        out.text_color = th.text_primary;
        if (s.inset) {
            out.bg_color = th.bg_inset;
            out.border_color = th.border;
            out.border_widths = .{ 1, 1, 1, 1 };
        }
    }

    if (s.transparent) {
        out.bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
        out.border_widths = .{ 0, 0, 0, 0 };
    }
    if (s.accent and kind == .panel) {
        out.bg_color = th.accent;
    }

    if (s.position) |p| {
        if (std.mem.eql(u8, p, "absolute")) out.position = .absolute;
    }
    if (s.direction) |d| {
        if (std.mem.eql(u8, d, "row")) out.direction = .row else if (std.mem.eql(u8, d, "column")) out.direction = .column;
    }
    if (s.layout_mode) |lm| {
        if (std.mem.eql(u8, lm, "grid")) out.layout_mode = .grid else if (std.mem.eql(u8, lm, "radial")) out.layout_mode = .radial;
    }
    if (s.flex_wrap) |fw| {
        if (std.mem.eql(u8, fw, "wrap")) out.flex_wrap = .wrap;
    }
    if (s.align_items) |ai| {
        if (std.mem.eql(u8, ai, "center")) out.align_items = .center else if (std.mem.eql(u8, ai, "start")) out.align_items = .start else if (std.mem.eql(u8, ai, "end")) out.align_items = .end;
    }
    if (s.justify_content) |jc| {
        if (std.mem.eql(u8, jc, "center")) out.justify_content = .center else if (std.mem.eql(u8, jc, "space_between")) out.justify_content = .space_between;
    }
    if (s.pointer_events) |pe| {
        if (std.mem.eql(u8, pe, "none")) out.pointer_events = .none else if (std.mem.eql(u8, pe, "children_only")) out.pointer_events = .children_only else if (std.mem.eql(u8, pe, "block")) out.pointer_events = .block;
    }
    if (s.text_align) |ta| {
        if (std.mem.eql(u8, ta, "center")) out.text_align = .center else if (std.mem.eql(u8, ta, "right")) out.text_align = .right;
    }
    if (s.text_overflow) |to| {
        if (std.mem.eql(u8, to, "ellipsis")) out.text_overflow = .ellipsis else if (std.mem.eql(u8, to, "shrink_to_fit")) out.text_overflow = .shrink_to_fit;
    }

    if (s.left) |v| out.left = v;
    if (s.top) |v| out.top = v;
    if (s.width) |w| out.width_spec = .{ .px = w };
    if (s.height) |h| {
        out.height_spec = .{ .px = h };
        if (s.min_height == null) out.min_height = h;
    }
    if (s.min_height) |mh| out.min_height = mh;
    if (s.padding) |pd| out.padding = pd;
    if (s.gap) |gp| out.gap = gp;
    if (s.font_scale) |fs| out.font_scale = fs;
    if (s.corner_radius) |cr| out.corner_radii = .{ cr, cr, cr, cr };
    if (s.radial_radius) |rr| out.radial.radius = rr;
    if (s.grid_columns) |gc| out.grid.columns = gc;
    if (s.grid_cell_w) |cw| out.grid.cell_width = cw;
    if (s.grid_cell_h) |ch| out.grid.cell_height = ch;
    if (s.col_span) |cs| out.col_span = cs;
    if (s.row_span) |rs| out.row_span = rs;
    if (s.visible) |v| out.visible = v;
    if (s.shadow) out.shadow = .{ .offset_x = 0, .offset_y = 6, .spread = 2, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.4 } };
    if (s.text_shadow) out.text_shadow = .{ .offset_x = 1, .offset_y = 1 };
    return out;
}

fn parseKind(k: []const u8) ui_core.NodeKind {
    if (std.mem.eql(u8, k, "button")) return .button;
    if (std.mem.eql(u8, k, "label")) return .label;
    if (std.mem.eql(u8, k, "textbox")) return .textbox;
    if (std.mem.eql(u8, k, "virtual_list")) return .virtual_list;
    return .panel;
}

fn spawnNodeRecursive(
    allocator: std.mem.Allocator,
    tree: *ui_core.UiTree,
    parent: ?usize,
    jn: JsonNode,
    th: ui_core.theme.UiTheme,
    hooks: Hooks,
) !usize {
    const kind = parseKind(jn.kind);
    const mask: ?u8 = if (jn.mask_char) |mc| (if (mc.len > 0) mc[0] else null) else null;
    const on_r: ?ui_core.CustomRenderFn = if (jn.on_render != null) hooks.canvas_cb else null;

    const idx = try tree.createNode(parent, .{
        .id = jn.id,
        .kind = kind,
        .text = jn.text orelse "",
        .action = jn.action orelse "",
        .style = buildStyle(jn.style, kind, th),
        .focusable = jn.focusable,
        .disabled = jn.disabled,
        .scrollable = jn.scrollable,
        .rich_text = jn.rich_text,
        .mask_char = mask,
        .on_render = on_r,
        .on_render_ctx = if (on_r != null) hooks.canvas_ctx else null,
    });

    if (jn.behavior) |btag| {
        if (hooks.attach_behavior) |attach_fn| {
            try attach_fn(hooks.behavior_ctx, idx, btag);
        }
    }

    if (jn.markup) |mk| {
        const before_len = tree.roots.items.len;
        try ui_markup.parseIntoTree(allocator, mk, tree);
        // Reparent any top-level roots created by markup under this host node.
        var r_i = before_len;
        while (r_i < tree.roots.items.len) {
            const child_root = tree.roots.items[r_i];
            try tree.reparent(child_root, idx);
            if (r_i < tree.roots.items.len and tree.roots.items[r_i] == child_root) {
                r_i += 1;
            }
        }
    }

    for (jn.children) |child| {
        _ = try spawnNodeRecursive(allocator, tree, idx, child, th, hooks);
    }
    return idx;
}

pub const LoadedSceneMeta = struct {
    title: []const u8,
    subtitle: []const u8,
    how_to_test: []const u8,
};

/// Parses embedded JSON scene `scene_index` and spawns its nodes under `stage_root`.
pub fn loadSceneIntoStage(
    allocator: std.mem.Allocator,
    scene_index: usize,
    tree: *ui_core.UiTree,
    stage_root: usize,
    hooks: Hooks,
    title_buf: []u8,
    subtitle_buf: []u8,
    how_to_test_buf: []u8,
) !LoadedSceneMeta {
    const src = scene_sources[scene_index % SCENE_COUNT];
    var parsed = try std.json.parseFromSlice(JsonScene, allocator, src, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    const th = resolveTheme(parsed.value.theme);
    for (parsed.value.nodes) |jn| {
        _ = try spawnNodeRecursive(allocator, tree, stage_root, jn, th, hooks);
    }

    const t_len = @min(title_buf.len, parsed.value.title.len);
    @memcpy(title_buf[0..t_len], parsed.value.title[0..t_len]);
    const s_len = @min(subtitle_buf.len, parsed.value.subtitle.len);
    @memcpy(subtitle_buf[0..s_len], parsed.value.subtitle[0..s_len]);
    const h_len = @min(how_to_test_buf.len, parsed.value.how_to_test.len);
    @memcpy(how_to_test_buf[0..h_len], parsed.value.how_to_test[0..h_len]);

    return .{
        .title = title_buf[0..t_len],
        .subtitle = subtitle_buf[0..s_len],
        .how_to_test = how_to_test_buf[0..h_len],
    };
}
