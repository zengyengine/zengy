//! Visual UI Framework Gallery (`examples/visual-ui/main.zig`).
//!
//! Data-driven multi-scene showcase powered by `UiRuntime` (`src/ui/runtime.zig`) and
//! 8 embedded JSON scene manifests (`examples/visual-ui/scenes/*.json`).
//!
//! Press `Tab` / `Shift+Tab` (or click the top scene pills) to cycle through all 8 scenes:
//!   01: Inventory (8x5 Grid), PNG Icons, Drag & Drop, 10k Virtual Catalog & ui_markup
//!   02: Universal Layout Sandbox (FlexWrap.wrap, Grid col_span/row_span, Radial)
//!   03: UiCanvas Vector Primitives (on_render, arcs, Bezier curves, animated telemetry)
//!   04: Extensible BehaviorDescriptor(KnobState) & EventRouter (capture -> target -> bubble)
//!   05: UiTheme Presets (Dark / Light / High Contrast), State Styles & ShadowSpec
//!   06: Typography, Rich Text ([color]/[icon]), Ellipsis, ShrinkToFit, Masked Input & Markup
//!   07: UiRouter (push/pop), TransitionManager (ping_pong/scale) & SpringSpec
//!   08: Clamped World Anchors, PointerEvents & SemanticTreeSnapshot (Accessibility)
//!
//! Global Controls:
//!   Tab / Shift+Tab : Next / Previous scene
//!   F1              : Toggle live UI Inspector (`paintInspector`)
//!   Esc             : Open / Close Pause & Settings modal
//!
//! Run with: `zig build run-visual-ui -Dzengy-profile=desktop`

const std = @import("std");
const engine = @import("engine");
const zengy = @import("zengy");
const window = @import("window");
const window_sdl3 = @import("window_sdl3");
const graphics = @import("graphics");
const draw_2d = @import("draw_2d");
const ui_core = @import("ui_core");
const ui_markup = @import("ui_markup");
const png_loader = @import("png_loader.zig");
const scene_loader = @import("scene_loader.zig");

const INVENTORY_SLOTS = 40;
const CONTAINER_SLOTS = 4;
const CATALOG_VISIBLE_ROWS = 6;
const CATALOG_TOTAL_ITEMS = 10_000;
const STAMINA_TRACK_INNER_W: f32 = 124.0;
const ITEM_KIND_COUNT = 11;

const c_canvas = graphics.Color{ .r = 0.038, .g = 0.052, .b = 0.082, .a = 1.0 };
const c_sidebar = graphics.Color{ .r = 0.052, .g = 0.070, .b = 0.105, .a = 1.0 };
const c_surface = graphics.Color{ .r = 0.075, .g = 0.098, .b = 0.142, .a = 1.0 };
const c_surface_inset = graphics.Color{ .r = 0.048, .g = 0.065, .b = 0.098, .a = 1.0 };
const c_surface_border = graphics.Color{ .r = 0.16, .g = 0.21, .b = 0.29, .a = 0.90 };
const c_emerald = graphics.Color{ .r = 0.18, .g = 0.72, .b = 0.48, .a = 1.0 };
const c_emerald_bright = graphics.Color{ .r = 0.34, .g = 0.92, .b = 0.64, .a = 1.0 };
const c_text_primary = graphics.Color{ .r = 0.93, .g = 0.95, .b = 0.99, .a = 1.0 };
const c_text_muted = graphics.Color{ .r = 0.62, .g = 0.70, .b = 0.82, .a = 1.0 };
const c_clear = graphics.Color{ .r = 0, .g = 0, .b = 0, .a = 0 };

const KnobState = struct {
    value: i32 = 50,
};

const knob_behavior = ui_core.behavior.BehaviorDescriptor(KnobState){};

const IconTextures = struct {
    items: [ITEM_KIND_COUNT]u64 = @splat(0),
    bag_accent: u64 = 0,
    bag_gold: u64 = 0,
    bag_neutral: u64 = 0,
    credits: u64 = 0,
    lightbulb: u64 = 0,
};

fn uploadEmbeddedPng(app: *engine.App, allocator: std.mem.Allocator, comptime path: []const u8) !u64 {
    const img = try png_loader.decodePngRgba8(allocator, @embedFile(path));
    defer img.deinit(allocator);
    return try graphics.createTextureRgba8(app, img.width, img.height, img.pixels);
}

const UiShowcaseState = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input: *window.InputService,
    rt_ui: ui_core.runtime.UiRuntime,
    rt: graphics.RenderTargetHandle,
    frame_arena: std.heap.ArenaAllocator,
    focus_stack: ui_core.focus.FocusStack = .{},
    drag_drop: ui_core.drag_drop.DragDropState = .{},
    tooltip: ui_core.focus.TooltipState = .{ .delay_s = 0.25 },
    loc: ui_core.localization.LocalizationTable,
    icons: IconTextures,

    active_scene: usize = 0,
    scene_title_buf: [128]u8 = undefined,
    scene_subtitle_buf: [256]u8 = undefined,
    scene_how_to_test_buf: [256]u8 = undefined,
    elapsed_s: f32 = 0.0,
    spring: ui_core.transitions.SpringSpec = .{ .value = 0.0, .target = 0.0, .stiffness = 180.0, .damping = 14.0 },
    s4_stop_prop: bool = false,
    s4_trace_buf: [512]u8 = undefined,
    s4_trace_len: usize = 0,

    // Persistent shell indices
    scene_tab_btns: [scene_loader.SCENE_COUNT]usize = undefined,
    scene_header_lbl_idx: usize = 0,
    scene_guide_desc_idx: usize = 0,
    scene_guide_test_idx: usize = 0,
    stage_root_idx: usize = 0,
    tooltip_idx: usize = 0,
    drag_badge_idx: usize = 0,
    drag_badge_icon_idx: usize = 0,
    modal_backdrop_idx: usize = 0,
    modal_root_idx: usize = 0,
    modal_resume_idx: usize = 0,
    modal_motion_idx: usize = 0,
    modal_wheel_idx: usize = 0,
    toast_banner_idx: usize = 0,

    // Scene 01 dynamic indices & state
    inventory_items: [INVENTORY_SLOTS]u64 = @splat(0),
    container_items: [CONTAINER_SLOTS]u64 = @splat(0),
    slot_nodes: [INVENTORY_SLOTS]usize = undefined,
    container_nodes: [CONTAINER_SLOTS]usize = undefined,
    container_icon_nodes: [CONTAINER_SLOTS]usize = undefined,
    catalog_row_nodes: [CATALOG_VISIBLE_ROWS]usize = undefined,
    catalog_row_icon_nodes: [CATALOG_VISIBLE_ROWS]usize = undefined,
    catalog_row_label_nodes: [CATALOG_VISIBLE_ROWS]usize = undefined,
    catalog_row_price_nodes: [CATALOG_VISIBLE_ROWS]usize = undefined,
    hud_status_idx: usize = 0,
    stamina_label_idx: usize = 0,
    stamina_fill_idx: usize = 0,
    top_preset_btn_idx: usize = 0,
    message_text_idx: usize = 0,
    catalog_title_idx: usize = 0,

    catalog_scroll_y: f32 = 0.0,
    credits: i64 = 1970,
    stamina: i64 = 92,
    wheel_hue: f32 = 155.0,
    next_spawn_item: u64 = 1,
    compact_locale: bool = false,
    modal_open: bool = false,
    show_inspector: bool = false,
    message_page: usize = 0,
    s8_behind_clicks: usize = 0,

    fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    const CatalogFilter = struct {
        matched_offsets: [ITEM_KIND_COUNT]usize = undefined,
        match_kind_count: usize = 0,
        total_matches: usize = 0,

        fn nthItemIndex(self: CatalogFilter, filtered_idx: usize) usize {
            const block = filtered_idx / self.match_kind_count;
            const rem = filtered_idx % self.match_kind_count;
            return block * ITEM_KIND_COUNT + self.matched_offsets[rem];
        }
    };

    fn computeCatalogFilter(self: *const UiShowcaseState) CatalogFilter {
        var filter: CatalogFilter = .{};
        var query: []const u8 = "";
        if (self.rt_ui.tree.findById("search_input")) |si| {
            const raw = self.rt_ui.tree.nodes.items[si].text;
            if (!std.mem.eql(u8, raw, "Type filter...")) {
                query = std.mem.trim(u8, raw, " \t\r\n");
            }
        }
        for (0..ITEM_KIND_COUNT) |offset| {
            if (containsIgnoreCase(itemFullTitle(offset + 1), query)) {
                filter.matched_offsets[filter.match_kind_count] = offset;
                filter.match_kind_count += 1;
            }
        }
        if (filter.match_kind_count > 0) {
            const full_blocks = CATALOG_TOTAL_ITEMS / ITEM_KIND_COUNT;
            const tail = CATALOG_TOTAL_ITEMS % ITEM_KIND_COUNT;
            var total = full_blocks * filter.match_kind_count;
            for (filter.matched_offsets[0..filter.match_kind_count]) |off| {
                if (off < tail) total += 1;
            }
            filter.total_matches = total;
        }
        return filter;
    }

    fn itemName(self: *const UiShowcaseState, id: u64) []const u8 {
        return switch (id) {
            1 => if (self.compact_locale) "APL" else "Apple",
            2 => if (self.compact_locale) "WOD" else "Wood",
            3 => if (self.compact_locale) "STN" else "Stone",
            4 => if (self.compact_locale) "ING" else "Ingot",
            5 => if (self.compact_locale) "LEF" else "Leaf",
            6 => if (self.compact_locale) "CRY" else "Crystal",
            7 => if (self.compact_locale) "POT" else "Potion",
            8 => if (self.compact_locale) "TRC" else "Torch",
            9 => if (self.compact_locale) "MED" else "Medkit",
            10 => if (self.compact_locale) "CEL" else "Cell",
            11 => if (self.compact_locale) "KEY" else "Keycard",
            else => "--",
        };
    }

    fn itemFullTitle(id: u64) []const u8 {
        return switch (id) {
            1 => "Fresh Apple (+10 STA)",
            2 => "Timber Bundle (Resource)",
            3 => "Quarry Stone (Resource)",
            4 => "Refined Metal Ingot",
            5 => "Botanical Leaf",
            6 => "Resonant Purple Crystal",
            7 => "Elixir Vial (+30 STA)",
            8 => "Field Torch (Tool)",
            9 => "Field Medkit (+25 HP)",
            10 => "High-Cap Power Cell",
            11 => "Sector Access Keycard",
            else => "Empty Slot",
        };
    }

    fn itemTex(self: *const UiShowcaseState, id: u64) u64 {
        if (id >= 1 and id <= ITEM_KIND_COUNT) return self.icons.items[id - 1];
        return 0;
    }

    fn addSampleItem(self: *UiShowcaseState) !void {
        for (0..INVENTORY_SLOTS) |i| {
            if (self.inventory_items[i] == 0) {
                self.inventory_items[i] = self.next_spawn_item;
                self.next_spawn_item = (self.next_spawn_item % ITEM_KIND_COUNT) + 1;
                if (self.active_scene == 0) try self.refreshScene01Texts();
                return;
            }
        }
    }

    fn refreshScene01Texts(self: *UiShowcaseState) !void {
        if (self.active_scene != 0) return;
        var buf: [160]u8 = undefined;

        const credits_msg = try std.fmt.bufPrint(&buf, "{s}: {d}", .{ self.loc.lookup("hud.credits"), self.credits });
        try self.rt_ui.tree.setText(self.hud_status_idx, credits_msg);

        const sta_msg = try std.fmt.bufPrint(&buf, "STA {d}%", .{self.stamina});
        try self.rt_ui.tree.setText(self.stamina_label_idx, sta_msg);
        const sta_ratio = std.math.clamp(@as(f32, @floatFromInt(self.stamina)) / 100.0, 0.0, 1.0);
        self.rt_ui.tree.nodes.items[self.stamina_fill_idx].style.width_spec = .{ .px = STAMINA_TRACK_INNER_W * sta_ratio };
        self.rt_ui.tree.markLayoutDirty();

        try self.rt_ui.tree.setText(self.top_preset_btn_idx, if (self.compact_locale) "Presets: Compact" else "Presets: Full");

        for (0..INVENTORY_SLOTS) |i| {
            const id = self.inventory_items[i];
            const node = &self.rt_ui.tree.nodes.items[self.slot_nodes[i]];
            if (id != 0) {
                try self.rt_ui.tree.setText(self.slot_nodes[i], "");
                node.paint_extra = .{ .image = .{ .texture_id = self.itemTex(id), .width = 32, .height = 32 } };
                node.style.bg_color = .{ .r = 0.09, .g = 0.20, .b = 0.16, .a = 1.0 };
                node.style.hover_bg_color = .{ .r = 0.14, .g = 0.30, .b = 0.23, .a = 1.0 };
                node.style.border_color = c_emerald;
                node.style.hover_border_color = c_emerald_bright;
            } else {
                const num_txt = try std.fmt.bufPrint(&buf, "{d}", .{i + 1});
                try self.rt_ui.tree.setText(self.slot_nodes[i], num_txt);
                node.paint_extra = .none;
                node.style.bg_color = .{ .r = 0.105, .g = 0.128, .b = 0.180, .a = 1.0 };
                node.style.hover_bg_color = .{ .r = 0.15, .g = 0.185, .b = 0.26, .a = 1.0 };
                node.style.border_color = c_surface_border;
                node.style.hover_border_color = c_emerald;
                node.style.text_color = c_text_muted;
            }
        }

        for (0..CONTAINER_SLOTS) |i| {
            const id = self.container_items[i];
            const node = &self.rt_ui.tree.nodes.items[self.container_nodes[i]];
            const icon_node = &self.rt_ui.tree.nodes.items[self.container_icon_nodes[i]];
            if (id != 0) {
                try self.rt_ui.tree.setText(self.container_nodes[i], self.itemName(id));
                icon_node.paint_extra = .{ .image = .{ .texture_id = self.itemTex(id), .width = 24, .height = 24 } };
                node.style.bg_color = .{ .r = 0.12, .g = 0.24, .b = 0.19, .a = 1.0 };
                node.style.hover_bg_color = .{ .r = 0.16, .g = 0.32, .b = 0.25, .a = 1.0 };
                node.style.border_color = c_emerald;
                node.style.hover_border_color = c_emerald_bright;
                node.style.text_color = c_text_primary;
            } else {
                const box_txt = try std.fmt.bufPrint(&buf, "Bag {d}", .{i + 1});
                try self.rt_ui.tree.setText(self.container_nodes[i], box_txt);
                icon_node.paint_extra = .{ .image = .{ .texture_id = if (i == 0) self.icons.bag_accent else self.icons.bag_gold, .width = 22, .height = 22 } };
                node.style.bg_color = .{ .r = 0.13, .g = 0.115, .b = 0.105, .a = 1.0 };
                node.style.hover_bg_color = .{ .r = 0.19, .g = 0.165, .b = 0.145, .a = 1.0 };
                node.style.border_color = .{ .r = 0.36, .g = 0.29, .b = 0.22, .a = 0.90 };
                node.style.hover_border_color = .{ .r = 0.88, .g = 0.68, .b = 0.36, .a = 1.0 };
                node.style.text_color = c_text_muted;
            }
        }

        const filter = self.computeCatalogFilter();
        const max_scroll = if (filter.total_matches > CATALOG_VISIBLE_ROWS)
            46.0 * @as(f32, @floatFromInt(filter.total_matches - CATALOG_VISIBLE_ROWS))
        else
            0.0;
        self.catalog_scroll_y = std.math.clamp(self.catalog_scroll_y, 0.0, max_scroll);

        const win = ui_core.binding.VirtualGridWindow.compute(filter.total_matches, 1, 46.0, self.catalog_scroll_y, 276.0, 0);
        const cat_hdr = if (filter.total_matches == 0)
            try std.fmt.bufPrint(&buf, "{s} (0 / 0)", .{self.loc.lookup("catalog.title")})
        else
            try std.fmt.bufPrint(&buf, "{s} (#{d}..#{d} / {d})", .{
                self.loc.lookup("catalog.title"),
                win.start_index + 1,
                @min(filter.total_matches, win.start_index + CATALOG_VISIBLE_ROWS),
                filter.total_matches,
            });
        try self.rt_ui.tree.setText(self.catalog_title_idx, cat_hdr);
        for (0..CATALOG_VISIBLE_ROWS) |r| {
            const filtered_idx = win.start_index + r;
            if (filtered_idx < filter.total_matches) {
                if (!self.rt_ui.tree.nodes.items[self.catalog_row_nodes[r]].style.visible) {
                    self.rt_ui.tree.setVisibility(self.catalog_row_nodes[r], true);
                }
                const item_idx = filter.nthItemIndex(filtered_idx);
                const cost = 15 + (item_idx % 20) * 5;
                const item_id: u64 = (item_idx % ITEM_KIND_COUNT) + 1;
                self.rt_ui.tree.nodes.items[self.catalog_row_icon_nodes[r]].paint_extra = .{
                    .image = .{ .texture_id = self.itemTex(item_id), .width = 28, .height = 28 },
                };
                const row_txt = try std.fmt.bufPrint(&buf, "Catalog Item #{d} ({s})", .{ item_idx + 1, self.itemName(item_id) });
                try self.rt_ui.tree.setText(self.catalog_row_label_nodes[r], row_txt);
                const price_txt = try std.fmt.bufPrint(&buf, "{d} CR", .{cost});
                try self.rt_ui.tree.setText(self.catalog_row_price_nodes[r], price_txt);
                self.rt_ui.tree.nodes.items[self.catalog_row_nodes[r]].user_tag = @intCast(cost);
            } else {
                if (self.rt_ui.tree.nodes.items[self.catalog_row_nodes[r]].style.visible) {
                    self.rt_ui.tree.setVisibility(self.catalog_row_nodes[r], false);
                }
            }
        }

        const msg_key = if ((self.message_page % 2) == 0) "msg.welcome" else "msg.hint";
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(self.allocator);
        try self.rt_ui.tree.wrapText(self.allocator, self.loc.lookup(msg_key), 650.0, 1.55, &lines);
        var joined: std.Io.Writer.Allocating = .init(self.allocator);
        defer joined.deinit();
        for (lines.items, 0..) |ln, li| {
            if (li > 0) try joined.writer.writeByte('\n');
            try joined.writer.writeAll(ln);
        }
        try self.rt_ui.tree.setText(self.message_text_idx, joined.written());
    }

    fn switchScene(self: *UiShowcaseState, next_idx: usize) !void {
        self.drag_drop.cancelDrag();
        self.tooltip.update(null, 0, 0, 0, 0, 0, 1280, 720);
        self.s8_behind_clicks = 0;
        self.active_scene = next_idx % scene_loader.SCENE_COUNT;

        // Clean up all children of stage_root atomically across all UiRuntime subsystems.
        while (self.rt_ui.tree.nodes.items[self.stage_root_idx].children.items.len > 0) {
            const stage_children = self.rt_ui.tree.nodes.items[self.stage_root_idx].children.items;
            const c_idx = stage_children[stage_children.len - 1];
            self.rt_ui.destroySubtree(c_idx);
        }
        while (self.rt_ui.router.pop(&self.rt_ui.tree) != null) {}
        self.rt_ui.tree.sanitizeFocus();

        // Update top scene pill highlights.
        for (0..scene_loader.SCENE_COUNT) |i| {
            const btn = &self.rt_ui.tree.nodes.items[self.scene_tab_btns[i]];
            const active = (i == self.active_scene);
            btn.style.bg_color = if (active) .{ .r = 0.12, .g = 0.34, .b = 0.24, .a = 1.0 } else c_surface_inset;
            btn.style.border_color = if (active) c_emerald_bright else c_surface_border;
            btn.style.text_color = if (active) c_text_primary else c_text_muted;
        }

        const meta = try scene_loader.loadSceneIntoStage(
            self.allocator,
            self.active_scene,
            &self.rt_ui.tree,
            self.stage_root_idx,
            .{
                .canvas_cb = renderTelemetryCanvas,
                .canvas_ctx = self,
                .attach_behavior = attachSceneBehavior,
                .behavior_ctx = self,
            },
            &self.scene_title_buf,
            &self.scene_subtitle_buf,
            &self.scene_how_to_test_buf,
        );
        try self.rt_ui.tree.setText(self.scene_header_lbl_idx, meta.title);
        var desc_buf: [320]u8 = undefined;
        const desc_txt = try std.fmt.bufPrint(&desc_buf, "About: {s}", .{meta.subtitle});
        try self.rt_ui.tree.setText(self.scene_guide_desc_idx, desc_txt);
        var test_buf: [320]u8 = undefined;
        const test_txt = try std.fmt.bufPrint(&test_buf, "How to Test: {s}", .{meta.how_to_test});
        try self.rt_ui.tree.setText(self.scene_guide_test_idx, test_txt);

        if (self.active_scene == 0) {
            try self.buildScene01Inventory();
            try self.refreshScene01Texts();
        } else if (self.active_scene == 3) {
            try self.setupScene04Events();
        } else if (self.active_scene == 6) {
            if (self.rt_ui.tree.findById("s7_screen_a")) |sa| {
                if (self.rt_ui.tree.idOf(sa)) |sid| try self.rt_ui.router.push(&self.rt_ui.tree, sid);
            }
        } else if (self.active_scene == 7) {
            try self.updateScene08Snapshot();
        }

        var toast_buf: [128]u8 = undefined;
        const t_msg = try std.fmt.bufPrint(&toast_buf, "Scene {d}/{d}: {s}", .{
            self.active_scene + 1,
            scene_loader.SCENE_COUNT,
            meta.title,
        });
        _ = try self.rt_ui.toasts.push(t_msg, 2.5, 1);
        self.rt_ui.tree.markLayoutDirty();
    }

    fn setupScene04Events(self: *UiShowcaseState) !void {
        if (self.rt_ui.tree.findById("s4_right")) |right_idx| {
            if (self.rt_ui.tree.idOf(right_idx)) |rid| {
                try self.rt_ui.events.on(rid, .click, true, onS4Capture, self);
                try self.rt_ui.events.on(rid, .click, false, onS4Bubble, self);
            }
        }
        if (self.rt_ui.tree.findById("s4_dispatch_btn")) |btn_idx| {
            if (self.rt_ui.tree.idOf(btn_idx)) |bid| {
                try self.rt_ui.events.on(bid, .click, false, onS4Target, self);
            }
        }
    }

    fn updateScene08Snapshot(self: *UiShowcaseState) !void {
        var sem: std.ArrayList(ui_core.accessibility.SemanticNode) = .empty;
        defer sem.deinit(self.allocator);
        try ui_core.accessibility.buildSemanticSnapshot(self.allocator, &self.rt_ui.tree, &sem);

        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        try out.writer.print("Live Semantic Nodes: {d}\n", .{sem.items.len});
        const limit = @min(sem.items.len, 10);
        for (sem.items[0..limit]) |sn| {
            try out.writer.print("- [{s}] \"{s}\" (focused={}, disabled={})\n", .{
                @tagName(sn.role),
                sn.label[0..@min(sn.label.len, 24)],
                sn.focused,
                sn.disabled,
            });
        }
        if (self.rt_ui.tree.findById("s8_a11y_dump")) |dump_idx| {
            try self.rt_ui.tree.setText(dump_idx, out.written());
        }
    }

    fn buildScene01Inventory(self: *UiShowcaseState) !void {
        const tree = &self.rt_ui.tree;
        const parent = self.stage_root_idx;

        // Toolbar
        const toolbar = try tree.createNode(parent, .{
            .id = "toolbar",
            .kind = .panel,
            .style = .{
                .position = .absolute,
                .left = 20,
                .top = 66,
                .direction = .row,
                .align_items = .center,
                .gap = 12,
                .padding_edges = ui_core.Edges.xy(14, 6),
                .width_spec = .{ .px = 1240 },
                .height_spec = .{ .px = 46 },
                .min_height = 46,
                .bg_color = c_surface,
                .border_color = c_surface_border,
                .border_widths = .{ 1, 1, 1, 1 },
                .corner_radii = .{ 10, 10, 10, 10 },
            },
        });
        _ = try tree.createNode(toolbar, .{
            .id = "cr_icon",
            .kind = .panel,
            .paint_extra = .{ .image = .{ .texture_id = self.icons.credits, .width = 24, .height = 24 } },
            .style = .{ .width_spec = .{ .px = 26 }, .height_spec = .{ .px = 26 }, .min_height = 26, .padding = 0, .bg_color = c_clear },
        });
        self.hud_status_idx = try tree.createNode(toolbar, .{
            .id = "hud_status",
            .kind = .label,
            .style = .{ .width_spec = .{ .px = 148 }, .height_spec = .{ .px = 28 }, .min_height = 28, .padding = 0, .bg_color = c_clear, .font_scale = 1.75, .text_color = c_text_primary },
        });
        self.stamina_label_idx = try tree.createNode(toolbar, .{
            .id = "sta_label",
            .kind = .label,
            .style = .{ .width_spec = .{ .px = 82 }, .height_spec = .{ .px = 28 }, .min_height = 28, .padding = 0, .bg_color = c_clear, .font_scale = 1.55, .text_align = .right, .text_color = c_text_muted },
        });
        const stamina_track = try tree.createNode(toolbar, .{
            .id = "sta_track",
            .kind = .panel,
            .style = .{ .width_spec = .{ .px = 130 }, .height_spec = .{ .px = 16 }, .min_height = 16, .padding = 2, .bg_color = c_surface_inset, .border_color = c_surface_border, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 8, 8, 8, 8 } },
        });
        self.stamina_fill_idx = try tree.createNode(stamina_track, .{
            .id = "sta_fill",
            .kind = .panel,
            .paint_extra = .{ .gradient = .{ .kind = .linear_horizontal, .stops = .{ c_emerald, c_emerald_bright, c_emerald_bright, c_emerald } } },
            .style = .{ .width_spec = .{ .px = STAMINA_TRACK_INNER_W }, .height_spec = .{ .px = 10 }, .min_height = 10, .padding = 0, .bg_color = c_clear, .corner_radii = .{ 5, 5, 5, 5 } },
        });
        _ = try tree.createNode(toolbar, .{
            .id = "btn_add_item",
            .kind = .button,
            .text = "+ Add Item (I)",
            .action = "hud.add_item",
            .focusable = true,
            .style = .{
                .width_spec = .{ .px = 158 },
                .height_spec = .{ .px = 32 },
                .min_height = 32,
                .text_align = .center,
                .font_scale = 1.5,
                .bg_color = .{ .r = 0.13, .g = 0.34, .b = 0.24, .a = 1.0 },
                .hover_bg_color = .{ .r = 0.18, .g = 0.46, .b = 0.33, .a = 1.0 },
                .pressed_bg_color = .{ .r = 0.09, .g = 0.25, .b = 0.17, .a = 1.0 },
                .pressed_offset_y = 1.5,
                .border_color = c_emerald,
                .hover_border_color = c_emerald_bright,
                .border_widths = .{ 1, 1, 1, 1 },
                .corner_radii = .{ 8, 8, 8, 8 },
            },
        });
        self.top_preset_btn_idx = try tree.createNode(toolbar, .{
            .id = "hud_lang",
            .kind = .button,
            .action = "hud.toggle_lang",
            .focusable = true,
            .style = .{
                .width_spec = .{ .px = 175 },
                .height_spec = .{ .px = 32 },
                .min_height = 32,
                .text_align = .center,
                .font_scale = 1.5,
                .bg_color = c_surface_inset,
                .hover_bg_color = .{ .r = 0.12, .g = 0.16, .b = 0.23, .a = 1.0 },
                .border_color = c_surface_border,
                .border_widths = .{ 1, 1, 1, 1 },
                .corner_radii = .{ 7, 7, 7, 7 },
            },
        });

        // Search input via ui_markup reparented into stage_root
        const before_mk = tree.roots.items.len;
        try ui_markup.parseIntoTree(self.allocator,
            \\<panel id="markup_box">
            \\  <text-input id="search_input" focusable="true">Type filter...</text-input>
            \\</panel>
        , tree);
        if (before_mk < tree.roots.items.len) {
            try tree.reparent(tree.roots.items[before_mk], parent);
        }
        if (tree.findById("markup_box")) |mb| {
            tree.nodes.items[mb].style.position = .absolute;
            tree.nodes.items[mb].style.left = 835;
            tree.nodes.items[mb].style.top = 72;
            tree.nodes.items[mb].style.width_spec = .{ .px = 410 };
            tree.nodes.items[mb].style.height_spec = .{ .px = 34 };
            tree.nodes.items[mb].style.min_height = 34;
            tree.nodes.items[mb].style.padding = 0;
            tree.nodes.items[mb].style.bg_color = c_clear;
        }
        if (tree.findById("search_input")) |si| {
            const s_node = &tree.nodes.items[si];
            s_node.style.height_spec = .{ .px = 34 };
            s_node.style.min_height = 34;
            s_node.style.padding_edges = ui_core.Edges.xy(12, 7);
            s_node.style.font_scale = 1.5;
            s_node.style.bg_color = c_surface_inset;
            s_node.style.hover_bg_color = .{ .r = 0.07, .g = 0.09, .b = 0.14, .a = 1.0 };
            s_node.style.border_color = c_surface_border;
            s_node.style.hover_border_color = c_emerald;
            s_node.style.border_widths = .{ 1, 1, 1, 1 };
            s_node.style.corner_radii = .{ 8, 8, 8, 8 };
        }

        // Left Card: Inventory 8x5 Grid & Quick Bags
        const inv_panel = try tree.createNode(parent, .{
            .id = "inv_panel",
            .kind = .panel,
            .style = .{
                .position = .absolute,
                .left = 20,
                .top = 122,
                .width_spec = .{ .px = 600 },
                .height_spec = .{ .px = 416 },
                .padding = 14,
                .gap = 8,
                .bg_color = c_surface,
                .border_color = c_surface_border,
                .border_widths = .{ 1, 1, 1, 1 },
                .corner_radii = .{ 12, 12, 12, 12 },
                .shadow = .{ .offset_x = 0, .offset_y = 6, .spread = 2, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.40 } },
            },
        });
        _ = try tree.createNode(inv_panel, .{
            .id = "inv_title",
            .kind = .label,
            .text = "Inventory (8x5 Grid)  -  Click & Drag Icons",
            .style = .{ .min_height = 22, .padding = 0, .bg_color = c_clear, .font_scale = 1.75, .text_color = c_text_primary },
        });
        const inv_grid = try tree.createNode(inv_panel, .{
            .id = "inv_grid",
            .kind = .panel,
            .style = .{
                .layout_mode = .grid,
                .grid = .{ .columns = 8, .column_gap = 5, .row_gap = 5, .cell_width = 66, .cell_height = 49 },
                .width_spec = .{ .px = 572 },
                .height_spec = .{ .px = 268 },
                .padding = 0,
                .bg_color = c_clear,
            },
        });
        for (0..INVENTORY_SLOTS) |i| {
            var name_buf: [24]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "slot_{d}", .{i});
            self.slot_nodes[i] = try tree.createNode(inv_grid, .{
                .id = name,
                .kind = .button,
                .focusable = true,
                .style = .{ .min_height = 49, .font_scale = 1.4, .text_align = .center, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 7, 7, 7, 7 } },
            });
        }
        _ = try tree.createNode(inv_panel, .{
            .id = "container_title",
            .kind = .label,
            .text = "Quick Containers / Swap Zones",
            .style = .{ .min_height = 18, .padding = 0, .bg_color = c_clear, .font_scale = 1.4, .text_color = c_text_muted },
        });
        const container_row = try tree.createNode(inv_panel, .{
            .id = "container_row",
            .kind = .panel,
            .style = .{ .direction = .row, .gap = 8, .width_spec = .{ .px = 572 }, .height_spec = .{ .px = 46 }, .padding = 0, .bg_color = c_clear },
        });
        for (0..CONTAINER_SLOTS) |i| {
            var name_buf: [24]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "box_{d}", .{i});
            self.container_nodes[i] = try tree.createNode(container_row, .{
                .id = name,
                .kind = .button,
                .focusable = true,
                .style = .{
                    .direction = .row,
                    .align_items = .center,
                    .gap = 6,
                    .padding_edges = ui_core.Edges.xy(10, 4),
                    .width_spec = .{ .px = 136 },
                    .height_spec = .{ .px = 44 },
                    .min_height = 44,
                    .font_scale = 1.45,
                    .text_align = .center,
                    .border_widths = .{ 1, 1, 1, 1 },
                    .corner_radii = .{ 8, 8, 8, 8 },
                },
            });
            self.container_icon_nodes[i] = try tree.createNode(self.container_nodes[i], .{
                .id = "box_ic",
                .kind = .panel,
                .pickable = false,
                .style = .{ .width_spec = .{ .px = 24 }, .height_spec = .{ .px = 24 }, .min_height = 24, .padding = 0, .bg_color = c_clear },
            });
        }

        // Right Card: Virtual Catalog
        const catalog_panel = try tree.createNode(parent, .{
            .id = "catalog_panel",
            .kind = .panel,
            .style = .{
                .position = .absolute,
                .left = 636,
                .top = 122,
                .width_spec = .{ .px = 624 },
                .height_spec = .{ .px = 416 },
                .padding = 14,
                .gap = 8,
                .bg_color = c_surface,
                .border_color = c_surface_border,
                .border_widths = .{ 1, 1, 1, 1 },
                .corner_radii = .{ 12, 12, 12, 12 },
                .shadow = .{ .offset_x = 0, .offset_y = 6, .spread = 2, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.40 } },
            },
        });
        self.catalog_title_idx = try tree.createNode(catalog_panel, .{
            .id = "catalog_title",
            .kind = .label,
            .style = .{ .min_height = 26, .padding = 0, .bg_color = c_clear, .font_scale = 1.75, .text_color = c_text_primary },
        });
        for (0..CATALOG_VISIBLE_ROWS) |r| {
            var id_buf: [24]u8 = undefined;
            var act_buf: [24]u8 = undefined;
            const id_s = try std.fmt.bufPrint(&id_buf, "cat_row_{d}", .{r});
            const act_s = try std.fmt.bufPrint(&act_buf, "catalog.buy.{d}", .{r});
            self.catalog_row_nodes[r] = try tree.createNode(catalog_panel, .{
                .id = id_s,
                .kind = .button,
                .action = act_s,
                .focusable = true,
                .style = .{
                    .direction = .row,
                    .align_items = .center,
                    .gap = 10,
                    .padding_edges = ui_core.Edges.xy(10, 4),
                    .min_height = 46,
                    .height_spec = .{ .px = 46 },
                    .bg_color = .{ .r = 0.105, .g = 0.135, .b = 0.195, .a = 1.0 },
                    .hover_bg_color = .{ .r = 0.15, .g = 0.21, .b = 0.30, .a = 1.0 },
                    .border_color = c_surface_border,
                    .hover_border_color = c_emerald,
                    .border_widths = .{ 1, 1, 1, 1 },
                    .corner_radii = .{ 8, 8, 8, 8 },
                },
            });
            self.catalog_row_icon_nodes[r] = try tree.createNode(self.catalog_row_nodes[r], .{
                .id = "cat_ic",
                .kind = .panel,
                .pickable = false,
                .style = .{ .width_spec = .{ .px = 30 }, .height_spec = .{ .px = 30 }, .min_height = 30, .padding = 0, .bg_color = c_clear },
            });
            self.catalog_row_label_nodes[r] = try tree.createNode(self.catalog_row_nodes[r], .{
                .id = "cat_lbl",
                .kind = .label,
                .pickable = false,
                .style = .{ .width_spec = .{ .px = 410 }, .height_spec = .{ .px = 24 }, .min_height = 24, .padding = 0, .bg_color = c_clear, .font_scale = 1.45, .text_color = c_text_primary, .text_overflow = .ellipsis },
            });
            _ = try tree.createNode(self.catalog_row_nodes[r], .{
                .id = "cat_cr_ic",
                .kind = .panel,
                .pickable = false,
                .paint_extra = .{ .image = .{ .texture_id = self.icons.credits, .width = 18, .height = 18 } },
                .style = .{ .width_spec = .{ .px = 20 }, .height_spec = .{ .px = 20 }, .min_height = 20, .padding = 0, .bg_color = c_clear },
            });
            self.catalog_row_price_nodes[r] = try tree.createNode(self.catalog_row_nodes[r], .{
                .id = "cat_price",
                .kind = .label,
                .pickable = false,
                .style = .{ .width_spec = .{ .px = 78 }, .height_spec = .{ .px = 24 }, .min_height = 24, .padding = 0, .bg_color = c_clear, .font_scale = 1.45, .text_align = .right, .text_color = c_emerald_bright },
            });
        }

        // Bottom Tips Banner
        const msg_panel = try tree.createNode(parent, .{
            .id = "msg_panel",
            .kind = .panel,
            .style = .{
                .position = .absolute,
                .left = 20,
                .top = 548,
                .direction = .row,
                .align_items = .center,
                .gap = 14,
                .width_spec = .{ .px = 1240 },
                .height_spec = .{ .px = 76 },
                .padding = 12,
                .bg_color = c_surface,
                .border_color = c_surface_border,
                .border_widths = .{ 1, 1, 1, 1 },
                .corner_radii = .{ 12, 12, 12, 12 },
                .shadow = .{ .offset_x = 0, .offset_y = 6, .spread = 2, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.40 } },
            },
        });
        const tip_badge = try tree.createNode(msg_panel, .{
            .id = "tip_badge",
            .kind = .panel,
            .style = .{ .width_spec = .{ .px = 52 }, .height_spec = .{ .px = 52 }, .min_height = 52, .padding = 10, .bg_color = .{ .r = 0.10, .g = 0.24, .b = 0.18, .a = 1.0 }, .border_color = c_emerald, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 26, 26, 26, 26 } },
        });
        _ = try tree.createNode(tip_badge, .{
            .id = "tip_ic",
            .kind = .panel,
            .paint_extra = .{ .image = .{ .texture_id = self.icons.lightbulb, .width = 28, .height = 28 } },
            .style = .{ .width_spec = .{ .px = 30 }, .height_spec = .{ .px = 30 }, .min_height = 30, .padding = 0, .bg_color = c_clear },
        });
        const msg_body = try tree.createNode(msg_panel, .{
            .id = "msg_body",
            .kind = .panel,
            .style = .{ .width_spec = .{ .px = 920 }, .height_spec = .{ .px = 120 }, .padding = 0, .gap = 6, .bg_color = c_clear },
        });
        _ = try tree.createNode(msg_body, .{
            .id = "msg_hdr_lbl",
            .kind = .label,
            .text = "Interactive [color=#57EB9C]System Tips[/color]  (Tab: Next Scene | F1: Inspector)",
            .rich_text = true,
            .style = .{ .height_spec = .{ .px = 24 }, .min_height = 24, .padding = 0, .bg_color = c_clear, .font_scale = 1.7, .text_color = c_text_primary, .text_shadow = .{ .offset_x = 1, .offset_y = 1 } },
        });
        self.message_text_idx = try tree.createNode(msg_body, .{
            .id = "msg_text",
            .kind = .label,
            .style = .{ .min_height = 82, .padding = 10, .font_scale = 1.55, .bg_color = c_surface_inset, .border_color = c_surface_border, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 8, 8, 8, 8 } },
        });
        _ = try tree.createNode(msg_panel, .{
            .id = "msg_next",
            .kind = .button,
            .text = "Next Message",
            .action = "msg.next",
            .focusable = true,
            .style = .{
                .width_spec = .{ .px = 200 },
                .height_spec = .{ .px = 42 },
                .min_height = 42,
                .text_align = .center,
                .font_scale = 1.55,
                .bg_color = .{ .r = 0.13, .g = 0.34, .b = 0.24, .a = 1.0 },
                .hover_bg_color = .{ .r = 0.18, .g = 0.48, .b = 0.34, .a = 1.0 },
                .pressed_bg_color = .{ .r = 0.09, .g = 0.25, .b = 0.17, .a = 1.0 },
                .pressed_offset_y = 1.5,
                .border_color = c_emerald,
                .hover_border_color = c_emerald_bright,
                .border_widths = .{ 1, 1, 1, 1 },
                .corner_radii = .{ 8, 8, 8, 8 },
            },
        });
    }

    fn toggleModal(self: *UiShowcaseState) !void {
        self.modal_open = !self.modal_open;
        self.rt_ui.tree.setVisibility(self.modal_backdrop_idx, self.modal_open);
        if (self.modal_open) {
            const prev_focus = if (self.rt_ui.tree.focused_node) |fi| self.rt_ui.tree.idOf(fi) else null;
            try self.focus_stack.pushModal(self.allocator, self.rt_ui.tree.idOf(self.modal_root_idx).?, prev_focus);
            self.rt_ui.tree.setVisibility(self.modal_root_idx, true);
            self.rt_ui.tree.setFocus(self.modal_resume_idx, false);
            try self.rt_ui.transitions.start(.{
                .node = self.rt_ui.tree.idOf(self.modal_backdrop_idx).?,
                .duration_s = 0.22,
                .from_alpha = 0.0,
                .to_alpha = 0.74,
                .from_color = .{ .r = 0.02, .g = 0.03, .b = 0.06, .a = 0.0 },
                .to_color = .{ .r = 0.02, .g = 0.03, .b = 0.06, .a = 0.74 },
            });
            try self.rt_ui.transitions.start(.{
                .node = self.rt_ui.tree.idOf(self.modal_root_idx).?,
                .duration_s = 0.25,
                .from_alpha = 0.0,
                .to_alpha = 0.98,
                .from_color = .{ .r = 0.075, .g = 0.098, .b = 0.142, .a = 0.0 },
                .to_color = .{ .r = 0.075, .g = 0.098, .b = 0.142, .a = 0.98 },
            });
        } else {
            self.rt_ui.tree.setVisibility(self.modal_root_idx, false);
            var restored_idx: ?usize = null;
            if (self.focus_stack.popModal()) |prev_id| {
                restored_idx = self.rt_ui.tree.resolveId(prev_id);
            }
            self.rt_ui.tree.setFocus(restored_idx, false);
        }
    }
};

fn attachSceneBehavior(ctx: ?*anyopaque, node_idx: usize, tag: []const u8) anyerror!void {
    const st: *UiShowcaseState = @ptrCast(@alignCast(ctx.?));
    if (std.mem.eql(u8, tag, "knob")) {
        if (st.rt_ui.tree.idOf(node_idx)) |nid| {
            _ = try st.rt_ui.behaviors.attach(KnobState, nid, knob_behavior, KnobState{ .value = 50 });
        }
    }
}

fn renderTelemetryCanvas(
    ctx: ?*anyopaque,
    rect: ui_core.Rect,
    out_cmds: *std.ArrayList(graphics.DrawCommand),
    allocator: std.mem.Allocator,
) anyerror!void {
    const st: *UiShowcaseState = @ptrCast(@alignCast(ctx.?));
    var cv = ui_core.canvas.UiCanvas.init(allocator, out_cmds);
    try cv.save();
    defer cv.restore() catch {};

    // Grid background lines
    const grid_col = graphics.Color{ .r = 0.14, .g = 0.19, .b = 0.28, .a = 0.7 };
    var gx: f32 = 40.0;
    while (gx < rect.width) : (gx += 80.0) {
        try cv.drawLine(rect.x + gx, rect.y + 16, rect.x + gx, rect.y + rect.height - 16, 1.0, grid_col);
    }

    // Animated Arc Gauge
    const sweep = 1.2 + (@sin(st.elapsed_s * 1.5) * 0.5 + 0.5) * 4.2;
    try cv.drawCircle(rect.x + 190, rect.y + 210, 105, 36, .{ .r = 0.08, .g = 0.12, .b = 0.18, .a = 1.0 });
    try cv.drawArc(rect.x + 190, rect.y + 210, 96, -std.math.pi * 0.5, -std.math.pi * 0.5 + sweep, 40, 12.0, c_emerald_bright);

    // Quadratic Bezier Curve
    const cy_off = @sin(st.elapsed_s * 2.2) * 90.0;
    try cv.drawBezierQuadratic(
        rect.x + 360,
        rect.y + 300,
        rect.x + 580,
        rect.y + 150 + cy_off,
        rect.x + 780,
        rect.y + 260,
        36,
        4.0,
        .{ .r = 0.38, .g = 0.72, .b = 0.98, .a = 1.0 },
    );

    // Live Bar Chart
    for (0..8) |bi| {
        const phase = st.elapsed_s * 2.4 + @as(f32, @floatFromInt(bi)) * 0.65;
        const h = 60.0 + (@sin(phase) * 0.5 + 0.5) * 240.0;
        const bx = rect.x + 830.0 + @as(f32, @floatFromInt(bi)) * 42.0;
        const by = rect.y + 360.0 - h;
        try cv.fillRoundedRect(bx, by, 28.0, h, 4.0, if (bi % 2 == 0) c_emerald else .{ .r = 0.32, .g = 0.62, .b = 0.96, .a = 1.0 });
    }
}

fn onS4Capture(ctx: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
    const st: *UiShowcaseState = @ptrCast(@alignCast(ctx.?));
    const prefix = "[1] Capture (s4_right)\n";
    @memcpy(st.s4_trace_buf[0..prefix.len], prefix);
    st.s4_trace_len = prefix.len;
    if (st.s4_stop_prop) {
        ev.stopPropagation();
        const stopped = "  -> stopPropagation() called! Target & Bubble skipped.\n";
        @memcpy(st.s4_trace_buf[st.s4_trace_len..][0..stopped.len], stopped);
        st.s4_trace_len += stopped.len;
    }
}

fn onS4Target(ctx: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
    const st: *UiShowcaseState = @ptrCast(@alignCast(ctx.?));
    const msg = "[2] Target (s4_dispatch_btn)\n";
    @memcpy(st.s4_trace_buf[st.s4_trace_len..][0..msg.len], msg);
    st.s4_trace_len += msg.len;
}

fn onS4Bubble(ctx: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
    const st: *UiShowcaseState = @ptrCast(@alignCast(ctx.?));
    const msg = "[3] Bubble (s4_right)\n";
    @memcpy(st.s4_trace_buf[st.s4_trace_len..][0..msg.len], msg);
    st.s4_trace_len += msg.len;
}

fn validateItemDrop(ctx: ?*anyopaque, payload: ui_core.drag_drop.DragPayload, target_id: ui_core.UiNodeId) bool {
    const st: *UiShowcaseState = @ptrCast(@alignCast(ctx.?));
    const target_idx = st.rt_ui.tree.resolveId(target_id) orelse return false;

    for (0..CONTAINER_SLOTS) |ci| {
        if (st.container_nodes[ci] == target_idx and st.container_items[ci] == 0) {
            st.container_items[ci] = payload.item_id;
            if (payload.user_data == 0 and payload.source_slot < INVENTORY_SLOTS) {
                st.inventory_items[payload.source_slot] = 0;
            } else if (payload.user_data == 1 and payload.source_slot < CONTAINER_SLOTS) {
                st.container_items[payload.source_slot] = 0;
            }
            return true;
        }
    }
    for (0..INVENTORY_SLOTS) |bi| {
        if (st.slot_nodes[bi] == target_idx and st.inventory_items[bi] == 0) {
            st.inventory_items[bi] = payload.item_id;
            if (payload.user_data == 0 and payload.source_slot < INVENTORY_SLOTS) {
                st.inventory_items[payload.source_slot] = 0;
            } else if (payload.user_data == 1 and payload.source_slot < CONTAINER_SLOTS) {
                st.container_items[payload.source_slot] = 0;
            }
            return true;
        }
    }
    return false;
}

fn onUiAction(user_ctx: ?*anyopaque, ev: engine.EventEnvelope) void {
    const st: *UiShowcaseState = @ptrCast(@alignCast(user_ctx orelse return));
    if (std.mem.startsWith(u8, ev.payload, "scene.select.")) {
        const idx = std.fmt.parseInt(usize, ev.payload["scene.select.".len..], 10) catch return;
        st.switchScene(idx) catch {};
    } else if (std.mem.eql(u8, ev.payload, "scene.next")) {
        st.switchScene(st.active_scene + 1) catch {};
    } else if (std.mem.eql(u8, ev.payload, "hud.toggle_lang")) {
        st.compact_locale = !st.compact_locale;
        st.loc.setLocale(if (st.compact_locale) "en-compact" else "en") catch {};
        _ = st.rt_ui.toasts.push(if (st.compact_locale) "Preset: Compact" else "Preset: Full", 2.0, 0) catch {};
        st.refreshScene01Texts() catch {};
    } else if (std.mem.eql(u8, ev.payload, "hud.add_item")) {
        st.addSampleItem() catch {};
        _ = st.rt_ui.toasts.push("Added item to inventory", 2.0, 1) catch {};
    } else if (std.mem.eql(u8, ev.payload, "hud.pause") or std.mem.eql(u8, ev.payload, "modal.resume")) {
        st.toggleModal() catch {};
    } else if (std.mem.eql(u8, ev.payload, "modal.motion")) {
        st.rt_ui.transitions.reduced_motion = !st.rt_ui.transitions.reduced_motion;
        st.rt_ui.tree.setText(st.modal_motion_idx, if (st.rt_ui.transitions.reduced_motion) "Reduced Motion: ON" else "Reduced Motion: OFF") catch {};
    } else if (std.mem.eql(u8, ev.payload, "msg.next")) {
        st.message_page += 1;
        st.refreshScene01Texts() catch {};
    } else if (std.mem.startsWith(u8, ev.payload, "catalog.buy.")) {
        const idx = std.fmt.parseInt(usize, ev.payload["catalog.buy.".len..], 10) catch return;
        if (idx < CATALOG_VISIBLE_ROWS) {
            const cost: i64 = @intCast(st.rt_ui.tree.nodes.items[st.catalog_row_nodes[idx]].user_tag);
            if (st.credits >= cost) {
                st.credits -= cost;
                st.stamina = @min(@as(i64, 100), st.stamina + 2);
                st.addSampleItem() catch {};
                st.refreshScene01Texts() catch {};
            }
        }
    } else if (std.mem.eql(u8, ev.payload, "s2.width.320") or std.mem.eql(u8, ev.payload, "s2.width.560")) {
        const w: f32 = if (std.mem.endsWith(u8, ev.payload, "320")) 320.0 else 560.0;
        if (st.rt_ui.tree.findById("s2_wrap_box")) |wb| {
            st.rt_ui.tree.nodes.items[wb].style.width_spec = .{ .px = w };
            st.rt_ui.tree.markLayoutDirty();
        }
    } else if (std.mem.eql(u8, ev.payload, "s4.knob_a") or std.mem.eql(u8, ev.payload, "s4.knob_b")) {
        const id_str = if (std.mem.endsWith(u8, ev.payload, "a")) "s4_knob_a" else "s4_knob_b";
        if (st.rt_ui.tree.findById(id_str)) |kidx| {
            if (st.rt_ui.tree.idOf(kidx)) |kid| {
                if (st.rt_ui.behaviors.getState(KnobState, kid)) |ks| {
                    ks.value = @mod(ks.value + 15, 105);
                    var b: [32]u8 = undefined;
                    const txt = std.fmt.bufPrint(&b, "Knob: {d}%", .{ks.value}) catch return;
                    st.rt_ui.tree.setText(kidx, txt) catch {};
                }
            }
        }
    } else if (std.mem.eql(u8, ev.payload, "s4.toggle_stop")) {
        st.s4_stop_prop = !st.s4_stop_prop;
        if (st.rt_ui.tree.findById("s4_stop_btn")) |bi| {
            st.rt_ui.tree.setText(bi, if (st.s4_stop_prop) "stopPropagation: ON (Click to toggle)" else "stopPropagation: OFF (Click to toggle)") catch {};
        }
    } else if (std.mem.eql(u8, ev.payload, "s4.dispatch")) {
        if (st.rt_ui.tree.findById("s4_dispatch_btn")) |bi| {
            if (st.rt_ui.tree.idOf(bi)) |bid| {
                var uev = ui_core.event_router.UiEvent{ .kind = .click, .target = bid, .current_target = bid };
                st.rt_ui.events.dispatch(&st.rt_ui.tree, bi, &uev) catch {};
                if (st.rt_ui.tree.findById("s4_trace_lbl")) |tl| {
                    st.rt_ui.tree.setText(tl, st.s4_trace_buf[0..st.s4_trace_len]) catch {};
                }
            }
        }
    } else if (std.mem.startsWith(u8, ev.payload, "s5.theme.")) {
        const th = if (std.mem.endsWith(u8, ev.payload, "light"))
            ui_core.theme.UiTheme.light()
        else if (std.mem.endsWith(u8, ev.payload, "hc"))
            ui_core.theme.UiTheme.highContrast()
        else
            ui_core.theme.UiTheme.dark();
        if (st.rt_ui.tree.findById("s5_card")) |ci| th.applyPanelStyle(&st.rt_ui.tree.nodes.items[ci].style);
        if (st.rt_ui.tree.findById("s5_preview_card")) |pi| {
            th.applyPanelStyle(&st.rt_ui.tree.nodes.items[pi].style);
            st.rt_ui.tree.nodes.items[pi].style.bg_color = th.bg_inset;
        }
        if (st.rt_ui.tree.findById("s5_hdr")) |hi| st.rt_ui.tree.nodes.items[hi].style.text_color = th.text_primary;
        if (st.rt_ui.tree.findById("s5_preview_title")) |ti| st.rt_ui.tree.nodes.items[ti].style.text_color = th.text_primary;
        if (st.rt_ui.tree.findById("s5_preview_desc")) |di| st.rt_ui.tree.nodes.items[di].style.text_color = th.text_muted;
        st.rt_ui.tree.markPaintDirty();
    } else if (std.mem.eql(u8, ev.payload, "s7.push")) {
        if (st.rt_ui.router.stack.items.len < 2) {
            if (st.rt_ui.tree.findById("s7_screen_b")) |sb| {
                if (st.rt_ui.tree.idOf(sb)) |sid| st.rt_ui.router.push(&st.rt_ui.tree, sid) catch {};
            }
        }
    } else if (std.mem.eql(u8, ev.payload, "s7.pop")) {
        if (st.rt_ui.router.stack.items.len > 1) {
            _ = st.rt_ui.router.pop(&st.rt_ui.tree);
        }
    } else if (std.mem.eql(u8, ev.payload, "s8.behind_click")) {
        st.s8_behind_clicks += 1;
        if (st.rt_ui.tree.findById("s8_pe_status")) |psi| {
            var pb: [96]u8 = undefined;
            const ps = std.fmt.bufPrint(&pb, "Clicks through PointerEvents.none overlay: {d}", .{st.s8_behind_clicks}) catch return;
            st.rt_ui.tree.setText(psi, ps) catch {};
        }
    } else if (std.mem.eql(u8, ev.payload, "s7.animate")) {
        if (st.rt_ui.tree.findById("s7_a_box")) |bi| {
            if (st.rt_ui.tree.idOf(bi)) |bid| {
                st.rt_ui.transitions.start(.{
                    .node = bid,
                    .duration_s = 0.55,
                    .ping_pong = true,
                    .repeat_count = 1,
                    .from_offset_x = 0.0,
                    .to_offset_x = 180.0,
                    .from_scale = 1.0,
                    .to_scale = 1.15,
                }) catch {};
            }
        }
    } else if (std.mem.eql(u8, ev.payload, "s7.spring")) {
        st.spring.velocity = 900.0;
        st.spring.target = if (st.spring.target < 100.0) 220.0 else 0.0;
    }
}

const VisualUiDispatchCtx = struct {
    st: *UiShowcaseState,
    events: *engine.EventBus,
};

fn visualUiWidgetDispatch(
    ctx_ptr: ?*anyopaque,
    tree: *ui_core.UiTree,
    target_idx: usize,
    ev: *ui_core.event_router.UiEvent,
    _: ?*anyopaque,
) bool {
    const dctx: *VisualUiDispatchCtx = @ptrCast(@alignCast(ctx_ptr orelse return false));
    const st = dctx.st;

    switch (ev.kind) {
        .pointer_down => {
            if (ev.button == 0) {
                var started_drag = false;
                if (st.active_scene == 0) {
                    for (0..INVENTORY_SLOTS) |bi| {
                        if (st.slot_nodes[bi] == target_idx and st.inventory_items[bi] != 0) {
                            st.drag_drop.beginDrag(tree.idOf(target_idx).?, .{
                                .source_slot = @intCast(bi),
                                .item_id = st.inventory_items[bi],
                                .user_data = 0,
                            }, ev.pointer_x, ev.pointer_y);
                            started_drag = true;
                            break;
                        }
                    }
                    if (!started_drag) {
                        for (0..CONTAINER_SLOTS) |ci| {
                            if (st.container_nodes[ci] == target_idx and st.container_items[ci] != 0) {
                                st.drag_drop.beginDrag(tree.idOf(target_idx).?, .{
                                    .source_slot = @intCast(ci),
                                    .item_id = st.container_items[ci],
                                    .user_data = 1,
                                }, ev.pointer_x, ev.pointer_y);
                                started_drag = true;
                                break;
                            }
                        }
                    }
                }
                if (!started_drag and !tree.nodes.items[target_idx].focusable) {
                    tree.setFocus(null, false);
                }
                return true;
            }
        },
        .click => {
            if (ev.button == 0 and !st.drag_drop.active) {
                _ = tree.handlePointerClick(ev.pointer_x, ev.pointer_y, dctx.events);
                return true;
            }
        },
        .wheel => {
            if (st.active_scene == 0 and !ui_core.focus.inputConsumed(tree) and @abs(ev.wheel_dy) > 0.001) {
                st.catalog_scroll_y = std.math.clamp(
                    st.catalog_scroll_y - ev.wheel_dy * 46.0,
                    0.0,
                    46.0 * @as(f32, @floatFromInt(CATALOG_TOTAL_ITEMS - CATALOG_VISIBLE_ROWS)),
                );
                st.refreshScene01Texts() catch {};
                ev.preventDefault();
                return true;
            }
        },
        .text_input => {
            if (st.active_scene == 0) {
                if (tree.findById("search_input")) |si| {
                    if (tree.focused_node == si and std.mem.eql(u8, tree.nodes.items[si].text, "Type filter...")) {
                        tree.setText(si, "") catch {};
                    }
                }
            }
            if ((tree.handleTextInput(ev.text) catch false) and st.active_scene == 0) {
                st.refreshScene01Texts() catch {};
            }
            return true;
        },
        .key_down => {
            if (ev.key_code == 42) { // Backspace
                if ((tree.handleBackspace() catch false) and st.active_scene == 0) {
                    st.refreshScene01Texts() catch {};
                }
                return true;
            }
        },
        else => {},
    }
    return false;
}

fn uiUpdateSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(UiShowcaseState) orelse return;
    const dt: f32 = @floatCast(ctx.dt);
    st.elapsed_s += dt;

    if (st.input.wasKeyPressed(58)) { // F1
        st.show_inspector = !st.show_inspector;
        _ = st.rt_ui.toasts.push(if (st.show_inspector) "UI Inspector: ON (F1)" else "UI Inspector: OFF (F1)", 2.0, 0) catch {};
    }
    if (st.input.wasKeyPressed(41)) { // Esc
        if (st.drag_drop.handleKeyCancel(true)) {
            st.rt_ui.tree.setVisibility(st.drag_badge_idx, false);
        } else if (ui_core.focus.inputConsumed(&st.rt_ui.tree)) {
            st.rt_ui.tree.setFocus(null, false);
        } else {
            try st.toggleModal();
        }
    }
    const shift_down = st.input.isKeyDown(225) or st.input.isKeyDown(229);
    if (!ui_core.focus.inputConsumed(&st.rt_ui.tree)) {
        if (st.input.wasKeyPressed(43)) { // Tab
            const next = if (shift_down) (st.active_scene + scene_loader.SCENE_COUNT - 1) % scene_loader.SCENE_COUNT else (st.active_scene + 1) % scene_loader.SCENE_COUNT;
            try st.switchScene(next);
        }
        if (st.active_scene == 0) {
            if (st.input.wasKeyPressed(15)) { // L
                st.compact_locale = !st.compact_locale;
                try st.loc.setLocale(if (st.compact_locale) "en-compact" else "en");
                try st.refreshScene01Texts();
            }
            if (st.input.wasKeyPressed(12)) { // I
                try st.addSampleItem();
            }
        }
    }

    const dir_opt: ?ui_core.focus.FocusDirection = if (st.input.wasKeyPressedOrRepeated(79))
        .right
    else if (st.input.wasKeyPressedOrRepeated(80))
        .left
    else if (st.input.wasKeyPressedOrRepeated(81))
        .down
    else if (st.input.wasKeyPressedOrRepeated(82))
        .up
    else
        null;
    if (dir_opt) |dir| {
        if (ui_core.focus.navigateDirectional(&st.rt_ui.tree, st.rt_ui.tree.focused_node, dir)) |next_idx| {
            st.rt_ui.tree.setFocus(next_idx, true);
        }
    }

    const px = window_sdl3.pixelSize(st.app);
    const dpi: f32 = if (px) |p| (if (p.dpi_scale > 0.0) p.dpi_scale else 1.0) else 1.0;
    const log_w: f32 = if (px) |p| @as(f32, @floatFromInt(p.width)) / dpi else 1280.0;
    const log_h: f32 = if (px) |p| @as(f32, @floatFromInt(p.height)) / dpi else 720.0;

    const backdrop = &st.rt_ui.tree.nodes.items[st.modal_backdrop_idx];
    backdrop.style.width_spec = .{ .px = log_w };
    backdrop.style.height_spec = .{ .px = log_h };

    var mods: u8 = 0;
    const ctrl_down = st.input.isKeyDown(224) or st.input.isKeyDown(228);
    const alt_down = st.input.isKeyDown(226) or st.input.isKeyDown(230);
    if (shift_down) mods |= 1;
    if (ctrl_down) mods |= 2;
    if (alt_down) mods |= 4;

    const snap: ui_core.runtime.UiRuntime.UiInputSnapshot = .{
        .mouse_x = st.input.mouse_x,
        .mouse_y = st.input.mouse_y,
        .left_down = st.input.isMouseDown(.left),
        .left_clicked = st.input.wasMouseClicked(.left),
        .left_released = st.input.wasMouseReleased(.left),
        .right_down = st.input.isMouseDown(.right),
        .right_clicked = st.input.wasMouseClicked(.right),
        .right_released = st.input.wasMouseReleased(.right),
        .middle_down = st.input.isMouseDown(.middle),
        .middle_clicked = st.input.wasMouseClicked(.middle),
        .middle_released = st.input.wasMouseReleased(.middle),
        .wheel_dy = st.input.scroll_y,
        .key_down_code = if (st.input.wasKeyPressedOrRepeated(42)) 42 else 0,
        .shift = shift_down,
        .ctrl = ctrl_down,
        .alt = alt_down,
        .modifiers = mods,
        .text = if (st.input.last_text_len > 0) st.input.last_text[0..st.input.last_text_len] else "",
        .timestamp_s = st.elapsed_s,
    };

    var dctx: VisualUiDispatchCtx = .{ .st = st, .events = ctx.events };
    _ = try st.rt_ui.stepWithInput(snap, &dctx, visualUiWidgetDispatch, null, dt, log_w, log_h, dpi);

    const hit = st.rt_ui.tree.hitTest(st.input.mouse_x, st.input.mouse_y);
    const hovered_id = if (hit) |h_idx| st.rt_ui.tree.idOf(h_idx) else null;

    if (st.input.wasMouseClicked(.left) and hit == null) {
        st.rt_ui.tree.setFocus(null, false);
    }

    if (st.drag_drop.active) {
        st.drag_drop.updateDrag(st.input.mouse_x, st.input.mouse_y, hovered_id);
        st.drag_drop.validateAlive(&st.rt_ui.tree);
        if (st.input.wasMouseReleased(.left)) {
            if (hovered_id) |tgt_id| {
                if (st.drag_drop.drop(&st.rt_ui.tree, tgt_id, validateItemDrop, st)) {
                    try st.refreshScene01Texts();
                }
            } else {
                st.drag_drop.cancelDrag();
            }
        } else if (!st.input.isMouseDown(.left)) {
            st.drag_drop.cancelDrag();
        }
    }

    const badge = &st.rt_ui.tree.nodes.items[st.drag_badge_idx];
    const show_badge = st.drag_drop.active and st.drag_drop.threshold_met;
    if (badge.style.visible != show_badge) st.rt_ui.tree.setVisibility(st.drag_badge_idx, show_badge);
    if (show_badge) {
        const bx = st.drag_drop.pointer_x + 12.0;
        const by = st.drag_drop.pointer_y + 12.0;
        if (badge.style.left != bx or badge.style.top != by) {
            badge.style.left = bx;
            badge.style.top = by;
            st.rt_ui.tree.markLayoutDirty();
        }
        st.rt_ui.tree.nodes.items[st.drag_badge_icon_idx].paint_extra = .{
            .image = .{ .texture_id = st.itemTex(st.drag_drop.payload.item_id), .width = 24, .height = 24 },
        };
        try st.rt_ui.tree.setText(st.drag_badge_idx, st.itemName(st.drag_drop.payload.item_id));
    }

    var tip_hover_id: ?ui_core.UiNodeId = null;
    var tip_item: u64 = 0;
    if (st.active_scene == 0 and hit != null) {
        const h_idx = hit.?;
        for (0..INVENTORY_SLOTS) |bi| {
            if (st.slot_nodes[bi] == h_idx and st.inventory_items[bi] != 0) {
                tip_hover_id = hovered_id;
                tip_item = st.inventory_items[bi];
                break;
            }
        }
    }
    st.tooltip.update(tip_hover_id, dt, st.input.mouse_x, st.input.mouse_y, 240.0, 36.0, log_w, log_h);
    const tip_node = &st.rt_ui.tree.nodes.items[st.tooltip_idx];
    const show_tip = st.tooltip.visible and !st.drag_drop.active and !st.modal_open;
    if (tip_node.style.visible != show_tip) st.rt_ui.tree.setVisibility(st.tooltip_idx, show_tip);
    if (show_tip) {
        if (tip_node.style.left != st.tooltip.x or tip_node.style.top != st.tooltip.y) {
            tip_node.style.left = st.tooltip.x;
            tip_node.style.top = st.tooltip.y;
            st.rt_ui.tree.markLayoutDirty();
        }
        try st.rt_ui.tree.setText(st.tooltip_idx, UiShowcaseState.itemFullTitle(tip_item));
    }

    if (st.active_scene == 2) {
        if (st.rt_ui.tree.findById("s3_canvas")) |_| st.rt_ui.tree.markPaintDirty();
    } else if (st.active_scene == 6) {
        const sx = st.spring.step(dt);
        if (st.rt_ui.tree.findById("s7_sp_box")) |sbi| {
            st.rt_ui.tree.setTransform(sbi, .{ .translate_x = sx });
        }
    } else if (st.active_scene == 7) {
        const id_m = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
        const wx = @cos(st.elapsed_s * 1.1) * 1.4;
        const wy = @sin(st.elapsed_s * 0.8) * 1.2;
        const clamped = ui_core.world_anchor.projectWorldAnchorClamped(id_m, .{ wx, wy, 0.5 }, log_w, log_h, 24.0);
        if (st.rt_ui.tree.findById("s8_wa_status")) |wi| {
            var wb: [128]u8 = undefined;
            const ws = try std.fmt.bufPrint(&wb, "WorldAnchor: ({d:.0}, {d:.0}) on_screen={} clamped={} angle={d:.2}", .{
                clamped.x,
                clamped.y,
                clamped.on_screen,
                clamped.clamped,
                clamped.arrow_angle_rad,
            });
            try st.rt_ui.tree.setText(wi, ws);
        }
    }

    if (st.modal_open and !st.rt_ui.transitions.reduced_motion) {
        st.wheel_hue = @mod(st.wheel_hue + dt * 45.0, 360.0);
        st.rt_ui.tree.nodes.items[st.modal_wheel_idx].paint_extra = .{
            .color_wheel = .{ .hue_deg = st.wheel_hue, .ring_width = 10.0 },
        };
        st.rt_ui.tree.markPaintDirty();
    }

    st.rt_ui.tree.layoutIfDirty(log_w, log_h);

    const toast_node = &st.rt_ui.tree.nodes.items[st.toast_banner_idx];
    if (st.rt_ui.toasts.items.items.len > 0) {
        const latest = st.rt_ui.toasts.items.items[st.rt_ui.toasts.items.items.len - 1];
        if (!toast_node.style.visible) st.rt_ui.tree.setVisibility(st.toast_banner_idx, true);
        const new_op = std.math.clamp(latest.remaining_s * 1.5, 0.0, 1.0);
        if (@abs(toast_node.style.opacity - new_op) > 0.001) {
            toast_node.style.opacity = new_op;
            st.rt_ui.tree.markPaintDirty();
        }
        try st.rt_ui.tree.setText(st.toast_banner_idx, latest.message);
    } else if (toast_node.style.visible) {
        st.rt_ui.tree.setVisibility(st.toast_banner_idx, false);
    }
}

fn uiRenderSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(UiShowcaseState) orelse return;
    const frame_alloc = st.frame_arena.allocator();
    defer _ = st.frame_arena.reset(.retain_capacity);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    try cmds.append(frame_alloc, .{ .clear = c_canvas });
    try st.rt_ui.paint(frame_alloc, &cmds);
    if (st.show_inspector) {
        try st.rt_ui.tree.paintInspector(frame_alloc, &cmds);
    }
    st.rt_ui.tree.clearDirtyFlags();

    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, cmds.items);
    _ = try st.gfx.present(st.rt);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer {
        if (gpa.deinit() == .leak) std.debug.print("[visual-ui] WARNING: memory leak detected\n", .{});
    }
    const allocator = gpa.allocator();

    var app = engine.App.init(allocator, .{});
    defer app.deinit();

    try zengy.bootstrap.registerModules(&app, .{
        .profile = .desktop,
        .renderer = .{ .ui = false },
    });

    try app.resources.insert(window_sdl3.WindowConfig, .{
        .title = "Zengy - Universal UI Framework Gallery (Tab to switch scenes)",
        .width = 1280,
        .height = 720,
        .resizable = true,
    });

    try app.scheduler.addSystem(.{ .name = "visual_ui.update", .stage = .update, .run = uiUpdateSystem });
    try app.scheduler.addSystem(.{ .name = "visual_ui.render", .stage = .render_extract, .run = uiRenderSystem });

    try app.initialize();

    const i_entry = try app.services.getService("engine.input", 1);
    const input: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));
    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));

    var icons = IconTextures{};
    icons.items[0] = try uploadEmbeddedPng(&app, allocator, "assets/items/apple_64.png");
    icons.items[1] = try uploadEmbeddedPng(&app, allocator, "assets/items/wood_bundle_64.png");
    icons.items[2] = try uploadEmbeddedPng(&app, allocator, "assets/items/stone_64.png");
    icons.items[3] = try uploadEmbeddedPng(&app, allocator, "assets/items/metal_ingot_64.png");
    icons.items[4] = try uploadEmbeddedPng(&app, allocator, "assets/items/leaf_64.png");
    icons.items[5] = try uploadEmbeddedPng(&app, allocator, "assets/items/purple_crystal_64.png");
    icons.items[6] = try uploadEmbeddedPng(&app, allocator, "assets/items/blue_potion_64.png");
    icons.items[7] = try uploadEmbeddedPng(&app, allocator, "assets/items/torch_64.png");
    icons.items[8] = try uploadEmbeddedPng(&app, allocator, "assets/items/medkit_64.png");
    icons.items[9] = try uploadEmbeddedPng(&app, allocator, "assets/items/battery_64.png");
    icons.items[10] = try uploadEmbeddedPng(&app, allocator, "assets/items/keycard_64.png");
    icons.bag_accent = try uploadEmbeddedPng(&app, allocator, "assets/ui/bag_accent_64.png");
    icons.bag_gold = try uploadEmbeddedPng(&app, allocator, "assets/ui/bag_gold_64.png");
    icons.bag_neutral = try uploadEmbeddedPng(&app, allocator, "assets/ui/bag_neutral_64.png");
    icons.credits = try uploadEmbeddedPng(&app, allocator, "assets/items/credits_64.png");
    icons.lightbulb = try uploadEmbeddedPng(&app, allocator, "assets/ui/lightbulb_accent_64.png");

    var loc = try ui_core.localization.LocalizationTable.init(allocator, "en", "en");
    defer loc.deinit();
    try loc.put("en", "hud.credits", "Credits");
    try loc.put("en-compact", "hud.credits", "CR");
    try loc.put("en", "catalog.title", "Virtual Catalog");
    try loc.put("en-compact", "catalog.title", "Catalog");
    try loc.put("en", "msg.welcome", "Press Tab / Shift+Tab to cycle 8 JSON scenes! Drag items between the 8x5 Grid and Bag zones, click catalog rows, or press Esc for Settings.");
    try loc.put("en-compact", "msg.welcome", "Tab: 8 JSON scenes | Drag Grid -> Bag | Esc: modal.");
    try loc.put("en", "msg.hint", "Use arrow keys for directional focus, hover slots for tooltips, press F1 for live UI Inspector, I to add item, and L to toggle preset.");
    try loc.put("en-compact", "msg.hint", "Tab: scenes | F1: inspector | I: add | L: preset.");

    var rt_ui = ui_core.runtime.UiRuntime.init(allocator);
    if (draw_2d.rendererOf(&app)) |r2d| {
        rt_ui.tree.measure_text_fn = draw_2d.measureTextWidth;
        rt_ui.tree.measure_text_with_font_fn = draw_2d.measureTextWidthWithFont;
        rt_ui.tree.measure_text_ctx = r2d;
    }

    // Persistent Top Scene Switcher Bar
    const scene_bar = try rt_ui.tree.createNode(null, .{
        .id = "scene_bar",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .left = 20,
            .top = 12,
            .direction = .row,
            .align_items = .center,
            .gap = 8,
            .padding_edges = ui_core.Edges.xy(12, 6),
            .width_spec = .{ .px = 1240 },
            .height_spec = .{ .px = 44 },
            .min_height = 44,
            .bg_color = c_sidebar,
            .border_color = c_surface_border,
            .border_widths = .{ 1, 1, 1, 1 },
            .corner_radii = .{ 10, 10, 10, 10 },
        },
    });
    var scene_tab_btns: [scene_loader.SCENE_COUNT]usize = undefined;
    for (0..scene_loader.SCENE_COUNT) |i| {
        var id_buf: [20]u8 = undefined;
        var lbl_buf: [8]u8 = undefined;
        var act_buf: [24]u8 = undefined;
        const id_s = try std.fmt.bufPrint(&id_buf, "sc_btn_{d}", .{i});
        const lbl_s = try std.fmt.bufPrint(&lbl_buf, "0{d}", .{i + 1});
        const act_s = try std.fmt.bufPrint(&act_buf, "scene.select.{d}", .{i});
        scene_tab_btns[i] = try rt_ui.tree.createNode(scene_bar, .{
            .id = id_s,
            .kind = .button,
            .text = lbl_s,
            .action = act_s,
            .focusable = true,
            .style = .{ .width_spec = .{ .px = 42 }, .height_spec = .{ .px = 30 }, .min_height = 30, .text_align = .center, .font_scale = 1.45, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 6, 6, 6, 6 } },
        });
    }
    const scene_header_lbl_idx = try rt_ui.tree.createNode(scene_bar, .{
        .id = "scene_hdr",
        .kind = .label,
        .style = .{ .width_spec = .{ .px = 480 }, .height_spec = .{ .px = 28 }, .min_height = 28, .padding = 0, .bg_color = c_clear, .font_scale = 1.6, .text_color = c_text_primary },
    });
    _ = try rt_ui.tree.createNode(scene_bar, .{
        .id = "btn_next_scene",
        .kind = .button,
        .text = "Next Scene (Tab)",
        .action = "scene.next",
        .focusable = true,
        .style = .{ .width_spec = .{ .px = 175 }, .height_spec = .{ .px = 30 }, .min_height = 30, .text_align = .center, .font_scale = 1.45, .bg_color = .{ .r = 0.13, .g = 0.34, .b = 0.24, .a = 1.0 }, .hover_bg_color = .{ .r = 0.18, .g = 0.46, .b = 0.33, .a = 1.0 }, .border_color = c_emerald, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 6, 6, 6, 6 } },
    });
    _ = try rt_ui.tree.createNode(scene_bar, .{
        .id = "hud_pause",
        .kind = .button,
        .text = "Settings (Esc)",
        .action = "hud.pause",
        .focusable = true,
        .style = .{ .width_spec = .{ .px = 148 }, .height_spec = .{ .px = 30 }, .min_height = 30, .text_align = .center, .font_scale = 1.45, .bg_color = .{ .r = 0.22, .g = 0.16, .b = 0.34, .a = 1.0 }, .hover_bg_color = .{ .r = 0.32, .g = 0.23, .b = 0.48, .a = 1.0 }, .border_color = .{ .r = 0.44, .g = 0.32, .b = 0.62, .a = 0.85 }, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 6, 6, 6, 6 } },
    });

    // Swappable Scene Stage Root
    const stage_root_idx = try rt_ui.tree.createNode(null, .{
        .id = "stage_root",
        .kind = .panel,
        .pickable = false,
        .style = .{ .position = .absolute, .left = 0, .top = 0, .width_spec = .{ .px = 1280 }, .height_spec = .{ .px = 720 }, .padding = 0, .bg_color = c_clear, .pointer_events = .children_only },
    });

    // Persistent Bottom Scene Guide Banner (Description + How to Test)
    const scene_guide_bar = try rt_ui.tree.createNode(null, .{
        .id = "scene_guide_bar",
        .kind = .panel,
        .pickable = false,
        .style = .{
            .position = .absolute,
            .left = 20,
            .top = 634,
            .direction = .column,
            .justify_content = .center,
            .gap = 4,
            .padding_edges = ui_core.Edges.xy(16, 10),
            .width_spec = .{ .px = 1240 },
            .height_spec = .{ .px = 74 },
            .min_height = 74,
            .bg_color = c_sidebar,
            .border_color = c_surface_border,
            .border_widths = .{ 1, 1, 1, 1 },
            .corner_radii = .{ 10, 10, 10, 10 },
        },
    });
    const scene_guide_desc_idx = try rt_ui.tree.createNode(scene_guide_bar, .{
        .id = "scene_guide_desc",
        .kind = .label,
        .pickable = false,
        .style = .{ .width_spec = .{ .px = 1208 }, .height_spec = .{ .px = 24 }, .min_height = 24, .padding = 0, .bg_color = c_clear, .font_scale = 1.45, .text_color = c_emerald_bright },
    });
    const scene_guide_test_idx = try rt_ui.tree.createNode(scene_guide_bar, .{
        .id = "scene_guide_test",
        .kind = .label,
        .pickable = false,
        .style = .{ .width_spec = .{ .px = 1208 }, .height_spec = .{ .px = 24 }, .min_height = 24, .padding = 0, .bg_color = c_clear, .font_scale = 1.38, .text_color = c_text_primary },
    });

    // Modal Backdrop + Pause Modal
    const modal_backdrop_idx = try rt_ui.tree.createNode(null, .{
        .id = "modal_backdrop",
        .kind = .panel,
        .pickable = true,
        .style = .{ .position = .absolute, .layer = .modal, .visible = false, .left = 0, .top = 0, .width_spec = .{ .px = 1280 }, .height_spec = .{ .px = 720 }, .padding = 0, .bg_color = .{ .r = 0.02, .g = 0.03, .b = 0.06, .a = 0.74 } },
    });
    const modal_root_idx = try rt_ui.tree.createNode(null, .{
        .id = "pause_modal",
        .kind = .panel,
        .style = .{ .position = .absolute, .layer = .modal, .anchor = .center, .visible = false, .width_spec = .{ .px = 420 }, .height_spec = .{ .px = 330 }, .padding = 20, .gap = 12, .bg_color = c_surface, .border_color = c_emerald, .border_widths = .{ 1.5, 1.5, 1.5, 1.5 }, .corner_radii = .{ 14, 14, 14, 14 }, .shadow = .{ .offset_x = 0, .offset_y = 6, .spread = 2, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.45 } } },
    });
    const modal_hdr = try rt_ui.tree.createNode(modal_root_idx, .{
        .id = "modal_hdr",
        .kind = .panel,
        .style = .{ .direction = .row, .align_items = .center, .justify_content = .center, .gap = 10, .height_spec = .{ .px = 32 }, .min_height = 32, .padding = 0, .bg_color = c_clear },
    });
    _ = try rt_ui.tree.createNode(modal_hdr, .{
        .id = "modal_icon",
        .kind = .panel,
        .paint_extra = .{ .icon = .{ .kind = .settings, .size = 20, .color = c_emerald_bright } },
        .style = .{ .width_spec = .{ .px = 22 }, .height_spec = .{ .px = 22 }, .min_height = 22, .padding = 0, .bg_color = c_clear },
    });
    _ = try rt_ui.tree.createNode(modal_hdr, .{
        .id = "modal_title",
        .kind = .label,
        .text = "Pause & Settings",
        .style = .{ .width_spec = .{ .px = 220 }, .height_spec = .{ .px = 28 }, .min_height = 28, .padding = 0, .bg_color = c_clear, .font_scale = 2.0, .text_align = .center, .text_color = c_text_primary },
    });
    const modal_resume_idx = try rt_ui.tree.createNode(modal_root_idx, .{
        .id = "modal_resume",
        .kind = .button,
        .text = "Resume (Esc)",
        .action = "modal.resume",
        .focusable = true,
        .style = .{ .min_height = 42, .text_align = .center, .font_scale = 1.65, .bg_color = .{ .r = 0.13, .g = 0.34, .b = 0.24, .a = 1.0 }, .hover_bg_color = .{ .r = 0.18, .g = 0.48, .b = 0.34, .a = 1.0 }, .border_color = c_emerald, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 8, 8, 8, 8 } },
    });
    const modal_motion_idx = try rt_ui.tree.createNode(modal_root_idx, .{
        .id = "modal_motion",
        .kind = .button,
        .text = "Reduced Motion: OFF",
        .action = "modal.motion",
        .focusable = true,
        .style = .{ .min_height = 42, .text_align = .center, .font_scale = 1.65, .bg_color = .{ .r = 0.16, .g = 0.22, .b = 0.34, .a = 1.0 }, .hover_bg_color = .{ .r = 0.22, .g = 0.30, .b = 0.46, .a = 1.0 }, .border_color = c_surface_border, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 8, 8, 8, 8 } },
    });
    const modal_wheel_row = try rt_ui.tree.createNode(modal_root_idx, .{
        .id = "modal_wheel_row",
        .kind = .panel,
        .style = .{ .direction = .row, .align_items = .center, .justify_content = .center, .gap = 14, .height_spec = .{ .px = 104 }, .min_height = 104, .padding = 10, .bg_color = c_surface_inset, .border_color = c_surface_border, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 10, 10, 10, 10 } },
    });
    const modal_wheel_idx = try rt_ui.tree.createNode(modal_wheel_row, .{
        .id = "modal_wheel",
        .kind = .panel,
        .paint_extra = .{ .color_wheel = .{ .hue_deg = 155.0, .ring_width = 10.0 } },
        .style = .{ .width_spec = .{ .px = 80 }, .height_spec = .{ .px = 80 }, .min_height = 80, .padding = 0, .bg_color = c_clear },
    });
    _ = try rt_ui.tree.createNode(modal_wheel_row, .{
        .id = "modal_wheel_lbl",
        .kind = .label,
        .text = "HSL Color Wheel\nLive Overlay",
        .style = .{ .width_spec = .{ .px = 230 }, .height_spec = .{ .px = 46 }, .min_height = 46, .padding = 0, .bg_color = c_clear, .font_scale = 1.5, .text_color = c_text_muted },
    });

    // Floating Overlays (Tooltip, Drag Badge, Toast Banner)
    const tooltip_idx = try rt_ui.tree.createNode(null, .{
        .id = "tooltip",
        .kind = .panel,
        .pickable = false,
        .style = .{ .position = .absolute, .layer = .overlay, .visible = false, .width_spec = .{ .px = 240 }, .height_spec = .{ .px = 36 }, .min_height = 36, .text_align = .center, .font_scale = 1.45, .bg_color = .{ .r = 0.04, .g = 0.055, .b = 0.09, .a = 0.96 }, .border_color = .{ .r = 0.88, .g = 0.72, .b = 0.30, .a = 1.0 }, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 6, 6, 6, 6 } },
    });
    const drag_badge_idx = try rt_ui.tree.createNode(null, .{
        .id = "drag_badge",
        .kind = .panel,
        .pickable = false,
        .style = .{ .position = .absolute, .layer = .overlay, .visible = false, .direction = .row, .align_items = .center, .gap = 6, .padding_edges = ui_core.Edges.xy(8, 4), .width_spec = .{ .px = 148 }, .height_spec = .{ .px = 36 }, .min_height = 36, .text_align = .center, .font_scale = 1.5, .bg_color = .{ .r = 0.13, .g = 0.34, .b = 0.24, .a = 0.96 }, .border_color = c_emerald_bright, .border_widths = .{ 1.5, 1.5, 1.5, 1.5 }, .corner_radii = .{ 8, 8, 8, 8 } },
    });
    const drag_badge_icon_idx = try rt_ui.tree.createNode(drag_badge_idx, .{
        .id = "drag_badge_ic",
        .kind = .panel,
        .pickable = false,
        .style = .{ .width_spec = .{ .px = 24 }, .height_spec = .{ .px = 24 }, .min_height = 24, .padding = 0, .bg_color = c_clear },
    });
    const toast_banner_idx = try rt_ui.tree.createNode(null, .{
        .id = "toast_banner",
        .kind = .panel,
        .pickable = false,
        .style = .{ .position = .absolute, .layer = .overlay, .anchor = .top_right, .top = 64, .right = 16, .visible = false, .width_spec = .{ .px = 310 }, .height_spec = .{ .px = 38 }, .min_height = 38, .text_align = .center, .font_scale = 1.45, .bg_color = .{ .r = 0.11, .g = 0.27, .b = 0.20, .a = 0.96 }, .border_color = c_emerald_bright, .border_widths = .{ 1, 1, 1, 1 }, .corner_radii = .{ 8, 8, 8, 8 }, .shadow = .{ .offset_x = 0, .offset_y = 4, .spread = 1, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.45 } } },
    });

    const px = window_sdl3.pixelSize(&app);
    const rt = try gfx.createSurface(1, if (px) |p| p.width else 1280, if (px) |p| p.height else 720);

    var state = UiShowcaseState{
        .allocator = allocator,
        .app = &app,
        .gfx = gfx,
        .input = input,
        .rt_ui = rt_ui,
        .rt = rt,
        .frame_arena = std.heap.ArenaAllocator.init(allocator),
        .loc = loc,
        .icons = icons,
        .scene_tab_btns = scene_tab_btns,
        .scene_header_lbl_idx = scene_header_lbl_idx,
        .scene_guide_desc_idx = scene_guide_desc_idx,
        .scene_guide_test_idx = scene_guide_test_idx,
        .stage_root_idx = stage_root_idx,
        .tooltip_idx = tooltip_idx,
        .drag_badge_idx = drag_badge_idx,
        .drag_badge_icon_idx = drag_badge_icon_idx,
        .modal_backdrop_idx = modal_backdrop_idx,
        .modal_root_idx = modal_root_idx,
        .modal_resume_idx = modal_resume_idx,
        .modal_motion_idx = modal_motion_idx,
        .modal_wheel_idx = modal_wheel_idx,
        .toast_banner_idx = toast_banner_idx,
    };
    state.inventory_items[0] = 1;
    state.inventory_items[1] = 2;
    state.inventory_items[2] = 3;
    state.inventory_items[8] = 8;
    state.inventory_items[12] = 9;
    state.inventory_items[18] = 6;
    state.inventory_items[21] = 7;
    state.inventory_items[26] = 11;

    try app.resources.insert(UiShowcaseState, state);
    const st_ptr = app.resources.get(UiShowcaseState).?;
    defer {
        st_ptr.frame_arena.deinit();
        st_ptr.focus_stack.deinit(allocator);
        st_ptr.rt_ui.deinit();
    }
    try st_ptr.switchScene(0);
    _ = try app.events.subscribe(9002, "ui.action", onUiAction, st_ptr);

    try window_sdl3.runVisualLoop(&app);
}
