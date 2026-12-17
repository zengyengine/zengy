//! Interactive Survival HUD and Drag-and-Drop Inventory (`src/ui/hud_ui.zig`).
//!
//! Demonstrates how Zengy's retained UI stack composes cleanly over a 3D world:
//! - `ui_plume` builds styled panes, status labels, progress bars, and action buttons.
//! - `ui_widgets.WidgetManager` drives hover/click/focus behaviors on the buttons.
//! - `ui_core.drag_drop.DragDropState` powers backpack drag-and-drop:
//!   - Dragging a slot onto another slot moves, swaps, or merges identical stacks.
//!   - Dragging a consumable (`food`, `drink`, `medical`) directly onto the survivor in 3D
//!     uses/consumes 1 unit (`validateDrop` rejects non-consumables).
//!   - Dragging any item and releasing anywhere else over the 3D viewport drops 1 unit onto
//!     the ground at the cursor raycast spot (`dropped_item_id`).

const std = @import("std");
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");

const inventory = @import("../sim/inventory.zig");
const survival = @import("../sim/survival.zig");
const data_loader = @import("../sim/data_loader.zig");

pub const MAX_SLOTS = inventory.MAX_SLOTS;
/// Screen-space radius (logical pixels) around the survivor's projected center
/// where releasing a dragged consumable triggers direct Use-on-Player.
pub const PLAYER_USE_RADIUS_PX: f32 = 48.0;

pub const DragTargetKind = enum {
    none,
    slot,
    player_valid,
    player_invalid,
    world,
};

/// Per-frame UI actions forwarded by `main.zig` into simulation/client systems.
pub const FrameActions = struct {
    eat_pressed: bool = false,
    heal_pressed: bool = false,
    craft_pressed: bool = false,
    toggle_cam_pressed: bool = false,
    reset_pressed: bool = false,
    /// Set when the player drags an inventory slot onto the 3D viewport to drop it.
    dropped_item_id: ?[]const u8 = null,
    /// Logical UI screen coordinates of the drop point for raycasting onto the 3D floor.
    drop_screen_x: f32 = 0.0,
    drop_screen_y: f32 = 0.0,
    /// True when Escape cancelled an active drag operation instead of closing the game.
    consumed_escape: bool = false,
    /// Optional status notice produced by drag-and-drop or slot actions.
    notice: ?[]const u8 = null,
};

/// Context passed into `ui_core.drag_drop.DropValidatorFn` during target validation.
const DropValidatorCtx = struct {
    ui: *const HudUi,
    inv: *const inventory.Inventory,
    catalog: ?*const inventory.ItemCatalog,
};

/// Retained handles to the Survival HUD, bottom action hotbar, and backpack grid.
pub const HudUi = struct {
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const ui_plume.UiTheme,

    bag_open: bool = true,
    selected_slot: ?usize = null,
    drag_drop: ui_core.drag_drop.DragDropState = .{},
    drag_label_buf: [64]u8 = @splat(0),
    drag_label_len: usize = 0,
    drag_target_kind: DragTargetKind = .none,
    player_screen: ?[2]f32 = null,

    // Top-left Survival Status HUD
    status_root: usize,
    clock_label: usize,
    hp_label: usize,
    hp_bar: ui_plume.display.ProgressBarHandles,
    hunger_label: usize,
    hunger_bar: ui_plume.display.ProgressBarHandles,
    thirst_label: usize,
    thirst_bar: ui_plume.display.ProgressBarHandles,
    stamina_label: usize,
    stamina_bar: ui_plume.display.ProgressBarHandles,
    objective_label: usize,
    notice_label: usize,

    // Bottom action hotbar
    action_root: usize,
    btn_eat: ui_plume.controls.button.ButtonStyleMeta,
    btn_heal: ui_plume.controls.button.ButtonStyleMeta,
    btn_craft: ui_plume.controls.button.ButtonStyleMeta,
    btn_cam: ui_plume.controls.button.ButtonStyleMeta,
    btn_bag: ui_plume.controls.button.ButtonStyleMeta,
    btn_reset: ui_plume.controls.button.ButtonStyleMeta,

    // Right-side Backpack Inventory Grid & virtual Player/World drop targets
    inv_root: usize,
    weight_label: usize,
    slot_nodes: [MAX_SLOTS]ui_core.UiNodeId,
    slot_titles: [MAX_SLOTS]usize,
    slot_counts: [MAX_SLOTS]usize,
    player_drop_target: ui_core.UiNodeId,
    world_drop_target: ui_core.UiNodeId,
    inspect_label: usize,

    /// Builds all Plume panels, status bars, action buttons, and inventory slots in `tree`.
    pub fn init(
        tree: *ui_core.UiTree,
        mgr: *ui_widgets.WidgetManager,
        th: *const ui_plume.UiTheme,
        world_title: []const u8,
    ) !HudUi {
        // 1. Top-left Survival HUD pane (anchored absolute so 3D world renders unobstructed).
        const status_pane = try ui_plume.containers.pane(tree, null, th, world_title);
        {
            const rn = &tree.nodes.items[status_pane.root];
            rn.style.position = .absolute;
            rn.style.left = 14;
            rn.style.top = 14;
            rn.style.width = 296;
            rn.style.pointer_events = .children_only;
            const bn = &tree.nodes.items[status_pane.body];
            bn.style.gap = 5;
            bn.style.bg_color = .{ .r = 0.09, .g = 0.11, .b = 0.14, .a = 0.88 };
        }

        const clock_label = try ui_plume.display.label(tree, status_pane.body, th, .higher, "Day 1  09:00 | Iso", .accent);
        const hp_label = try ui_plume.display.label(tree, status_pane.body, th, .higher, "HP 100/100", .main);
        const hp_bar = try styledBar(tree, status_pane.body, th, 276, 1.0, .{ .r = 0.24, .g = 0.82, .b = 0.48, .a = 1.0 });

        const hunger_label = try ui_plume.display.label(tree, status_pane.body, th, .higher, "Hunger 100%", .small);
        const hunger_bar = try styledBar(tree, status_pane.body, th, 276, 1.0, .{ .r = 0.90, .g = 0.65, .b = 0.22, .a = 1.0 });

        const thirst_label = try ui_plume.display.label(tree, status_pane.body, th, .higher, "Thirst 100%", .small);
        const thirst_bar = try styledBar(tree, status_pane.body, th, 276, 1.0, .{ .r = 0.24, .g = 0.68, .b = 0.95, .a = 1.0 });

        const stamina_label = try ui_plume.display.label(tree, status_pane.body, th, .higher, "Stamina 100%", .small);
        const stamina_bar = try styledBar(tree, status_pane.body, th, 276, 1.0, .{ .r = 0.56, .g = 0.84, .b = 0.92, .a = 1.0 });

        _ = try ui_plume.display.separator(tree, status_pane.body, th, .higher, .horizontal, null);
        const objective_label = try ui_plume.display.label(tree, status_pane.body, th, .higher, "Crates: 0/0  Score: 0", .main);
        const notice_label = try ui_plume.display.label(tree, status_pane.body, th, .higher, "WASD Move | Space Dash | Drag items!", .dim);

        // 2. Bottom-center Action Bar with clickable Plume buttons.
        const action_root = try tree.createNode(null, .{
            .id = "hud_actions",
            .kind = .panel,
            .style = .{
                .position = .absolute,
                .anchor = .bottom_center,
                .bottom = 14,
                .width = 610,
                .height = 46,
                .direction = .row,
                .align_items = .center,
                .justify_content = .center,
                .gap = 8,
                .padding_edges = ui_core.Edges.xy(10, 8),
                .bg_color = .{ .r = 0.09, .g = 0.11, .b = 0.14, .a = 0.90 },
                .border_color = th.color(.pane_header_border, .base),
                .border_widths = .{ 1, 1, 1, 1 },
            },
        });
        const btn_eat = try ui_plume.controls.button.button(tree, mgr, th, action_root, .{ .label = "Eat/Drink [E]", .tag = "eat", .level = .higher });
        const btn_heal = try ui_plume.controls.button.button(tree, mgr, th, action_root, .{ .label = "Heal [H]", .tag = "heal", .level = .higher });
        const btn_craft = try ui_plume.controls.button.button(tree, mgr, th, action_root, .{ .label = "Craft Bandage [C]", .tag = "craft", .level = .higher });
        const btn_cam = try ui_plume.controls.button.button(tree, mgr, th, action_root, .{ .label = "Cam [V]", .tag = "cam", .level = .higher });
        const btn_bag = try ui_plume.controls.button.button(tree, mgr, th, action_root, .{ .label = "Bag [I]", .variant = .primary, .tag = "bag", .level = .higher });
        const btn_reset = try ui_plume.controls.button.button(tree, mgr, th, action_root, .{ .label = "Reset [R]", .tag = "reset", .level = .higher });

        // 3. Right-side Backpack Inventory Grid + USE/DROP Drag-and-Drop Zones.
        const inv_pane = try ui_plume.containers.pane(tree, null, th, "Backpack Inventory [I]");
        {
            const rn = &tree.nodes.items[inv_pane.root];
            rn.style.position = .absolute;
            rn.style.right = 14;
            rn.style.top = 14;
            rn.style.width = 342;
            const bn = &tree.nodes.items[inv_pane.body];
            bn.style.gap = 8;
            bn.style.bg_color = .{ .r = 0.09, .g = 0.11, .b = 0.14, .a = 0.90 };
        }

        const weight_label = try ui_plume.display.label(tree, inv_pane.body, th, .higher, "Weight: 0.0 / 18.0 kg", .dim);

        const grid_box = try tree.createNode(inv_pane.body, .{
            .id = "inv_grid",
            .kind = .panel,
            .style = .{
                .direction = .row,
                .flex_wrap = .wrap,
                .width = 322,
                .padding = 0,
                .gap = 6,
                .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                .pointer_events = .children_only,
            },
        });

        var slot_nodes: [MAX_SLOTS]ui_core.UiNodeId = undefined;
        var slot_titles: [MAX_SLOTS]usize = undefined;
        var slot_counts: [MAX_SLOTS]usize = undefined;

        for (0..MAX_SLOTS) |i| {
            // Each slot is `pickable = true`, while its text children disable pointer
            // hit-testing (`pointer_events = .none`) so `hitTest` returns the slot box itself.
            const slot_idx = try tree.createNode(grid_box, .{
                .id = "",
                .kind = .panel,
                .pickable = true,
                .user_tag = 100 + @as(u64, i),
                .cursor = .pointer,
                .style = .{
                    .direction = .column,
                    .justify_content = .center,
                    .width = 76,
                    .height = 56,
                    .min_height = 56,
                    .padding = 5,
                    .gap = 3,
                    .bg_color = .{ .r = 0.13, .g = 0.15, .b = 0.19, .a = 0.95 },
                    .border_color = .{ .r = 0.28, .g = 0.32, .b = 0.39, .a = 0.90 },
                    .border_widths = .{ 1, 1, 1, 1 },
                },
            });
            const t_idx = try tree.createNode(slot_idx, .{
                .id = "",
                .kind = .label,
                .text = "-",
                .pickable = false,
                .style = .{
                    .padding = 0,
                    .min_height = 14,
                    .font_scale = 1.65,
                    .text_align = .center,
                    .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                    .text_color = th.color(.text_main, .higher),
                    .pointer_events = .none,
                },
            });
            const c_idx = try tree.createNode(slot_idx, .{
                .id = "",
                .kind = .label,
                .text = "",
                .pickable = false,
                .style = .{
                    .padding = 0,
                    .min_height = 12,
                    .font_scale = 1.5,
                    .text_align = .center,
                    .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                    .text_color = th.color(.text_dim, .higher),
                    .pointer_events = .none,
                },
            });
            slot_nodes[i] = tree.idOf(slot_idx).?;
            slot_titles[i] = t_idx;
            slot_counts[i] = c_idx;
        }

        // Hidden zero-size logical markers so `DragDropState.drop` validates Player (Use) and
        // Screen/World (Drop) targets uniformly through `UiTree` IDs.
        const player_marker = try tree.createNode(null, .{
            .id = "player_drop_marker",
            .kind = .panel,
            .pickable = false,
            .style = .{ .position = .absolute, .left = 0, .top = 0, .width = 0, .height = 0, .min_height = 0, .padding = 0, .visible = false, .pointer_events = .none },
        });
        const world_marker = try tree.createNode(null, .{
            .id = "world_drop_marker",
            .kind = .panel,
            .pickable = false,
            .style = .{ .position = .absolute, .left = 0, .top = 0, .width = 0, .height = 0, .min_height = 0, .padding = 0, .visible = false, .pointer_events = .none },
        });

        const inspect_label = try ui_plume.display.label(
            tree,
            inv_pane.body,
            th,
            .higher,
            "Drag: slot, player (Use), or world (Drop)",
            .small,
        );

        return .{
            .tree = tree,
            .mgr = mgr,
            .th = th,
            .status_root = status_pane.root,
            .clock_label = clock_label,
            .hp_label = hp_label,
            .hp_bar = hp_bar,
            .hunger_label = hunger_label,
            .hunger_bar = hunger_bar,
            .thirst_label = thirst_label,
            .thirst_bar = thirst_bar,
            .stamina_label = stamina_label,
            .stamina_bar = stamina_bar,
            .objective_label = objective_label,
            .notice_label = notice_label,
            .action_root = action_root,
            .btn_eat = btn_eat,
            .btn_heal = btn_heal,
            .btn_craft = btn_craft,
            .btn_cam = btn_cam,
            .btn_bag = btn_bag,
            .btn_reset = btn_reset,
            .inv_root = inv_pane.root,
            .weight_label = weight_label,
            .slot_nodes = slot_nodes,
            .slot_titles = slot_titles,
            .slot_counts = slot_counts,
            .player_drop_target = tree.idOf(player_marker).?,
            .world_drop_target = tree.idOf(world_marker).?,
            .inspect_label = inspect_label,
        };
    }

    /// Toggles backpack visibility and refreshes the Bag toolbar button highlight.
    pub fn setBagOpen(self: *HudUi, open: bool) void {
        self.bag_open = open;
        self.tree.setVisibility(self.inv_root, open);
        self.btn_bag.variant = ui_plume.controls.button.ButtonVariant.selected(open);
        if (!open) {
            self.drag_drop.cancelDrag();
        }
    }

    /// Runs one interactive UI frame: layout, button clicks, drag-and-drop state,
    /// inventory actions, and Plume label/progress-bar synchronization.
    pub fn update(
        self: *HudUi,
        input: *window.InputService,
        win: ?*window.WindowService,
        viewport_w: f32,
        viewport_h: f32,
        dt_ms: f32,
        inv: *inventory.Inventory,
        catalog: ?*const inventory.ItemCatalog,
        surv_stats: *survival.SurvivalStats,
        hp: *i32,
        max_hp: i32,
        stamina: f32,
        clock: *const survival.WorldClock,
        ortho_mode: bool,
        crates_collected: u32,
        total_crates: u32,
        score: u32,
        extracted: bool,
        defeated: bool,
        world_notice: []const u8,
        player_screen: ?[2]f32,
    ) !FrameActions {
        var actions = FrameActions{};
        self.player_screen = player_screen;

        self.tree.layoutTree(viewport_w, viewport_h);
        try self.mgr.processFrameWithDt(self.tree, input, win, viewport_w, viewport_h, dt_ms);

        // Drain bottom action-bar button clicks emitted by `WidgetManager`.
        for (self.mgr.eventsSlice()) |ev| {
            if (ev.payload != .activate) continue;
            if (std.mem.eql(u8, ev.tag, "eat")) {
                actions.eat_pressed = true;
            } else if (std.mem.eql(u8, ev.tag, "heal")) {
                actions.heal_pressed = true;
            } else if (std.mem.eql(u8, ev.tag, "craft")) {
                actions.craft_pressed = true;
            } else if (std.mem.eql(u8, ev.tag, "cam")) {
                actions.toggle_cam_pressed = true;
            } else if (std.mem.eql(u8, ev.tag, "bag")) {
                self.setBagOpen(!self.bag_open);
            } else if (std.mem.eql(u8, ev.tag, "reset")) {
                actions.reset_pressed = true;
            }
        }

        // Keep DragDropState consistent if nodes vanished and handle Esc cancellation.
        self.drag_drop.validateAlive(self.tree);
        if (self.drag_drop.active and self.drag_drop.handleKeyCancel(input.wasKeyPressed(41))) {
            actions.consumed_escape = true;
            actions.notice = "drag cancelled";
        }

        // Process backpack pointer clicks + drag initiation + player/world drop resolution.
        try self.processBackpackDragDrop(input, inv, catalog, surv_stats, hp, max_hp, player_screen, &actions);

        // Synchronize Plume button styles after state changes.
        ui_plume.controls.button.syncButtonStyle(self.tree, self.th, self.btn_eat);
        ui_plume.controls.button.syncButtonStyle(self.tree, self.th, self.btn_heal);
        ui_plume.controls.button.syncButtonStyle(self.tree, self.th, self.btn_craft);
        ui_plume.controls.button.syncButtonStyle(self.tree, self.th, self.btn_cam);
        ui_plume.controls.button.syncButtonStyle(self.tree, self.th, self.btn_bag);
        ui_plume.controls.button.syncButtonStyle(self.tree, self.th, self.btn_reset);

        // Update Survival Status HUD labels and progress bars.
        try self.syncSurvivalHud(
            clock,
            ortho_mode,
            hp.*,
            max_hp,
            surv_stats,
            stamina,
            crates_collected,
            total_crates,
            score,
            extracted,
            defeated,
            actions.notice orelse world_notice,
        );

        // Update Backpack grid tiles, drop-zone highlight states, and inspector footer.
        if (self.bag_open) {
            const hit_nid = self.hitTestBackpack(input.mouse_x, input.mouse_y);
            try self.syncBackpackVisuals(inv, catalog, hit_nid);
        }

        self.tree.layoutTree(viewport_w, viewport_h);
        return actions;
    }

    /// Emits a floating card next to the cursor (and a highlight over the survivor when
    /// hovered for Use) while an inventory item is being dragged.
    pub fn appendDragOverlay(
        self: *const HudUi,
        allocator: std.mem.Allocator,
        cmds: *std.ArrayList(graphics.DrawCommand),
    ) !void {
        if (!self.drag_drop.active or !self.drag_drop.threshold_met) return;

        // Show an interactive target badge on the survivor while dragging.
        if (self.player_screen) |ps| {
            const p_hover = self.drag_target_kind == .player_valid or self.drag_target_kind == .player_invalid;
            const ring_col: graphics.Color = switch (self.drag_target_kind) {
                .player_valid => .{ .r = 0.24, .g = 0.90, .b = 0.50, .a = 0.95 },
                .player_invalid => .{ .r = 0.92, .g = 0.30, .b = 0.30, .a = 0.95 },
                else => .{ .r = 0.45, .g = 0.75, .b = 0.95, .a = if (p_hover) 0.9 else 0.45 },
            };
            try cmds.append(allocator, .{ .rounded_rect = .{
                .x = ps[0] - 42.0,
                .y = ps[1] - 42.0,
                .width = 84.0,
                .height = 84.0,
                .color = .{ .r = ring_col.r, .g = ring_col.g, .b = ring_col.b, .a = if (p_hover) 0.18 else 0.05 },
                .border_color = ring_col,
                .border_widths = .{ 2, 2, 2, 2 },
                .corner_radii = .{ 42, 42, 42, 42 },
            } });
        }

        const gx = self.drag_drop.pointer_x + 12.0;
        const gy = self.drag_drop.pointer_y + 12.0;
        const card_w: f32 = 152.0;
        const card_h: f32 = 46.0;

        const border_col: graphics.Color = switch (self.drag_target_kind) {
            .player_valid => .{ .r = 0.28, .g = 0.90, .b = 0.52, .a = 1.0 },
            .player_invalid => .{ .r = 0.92, .g = 0.32, .b = 0.32, .a = 1.0 },
            .world => .{ .r = 0.95, .g = 0.68, .b = 0.24, .a = 1.0 },
            .slot => .{ .r = 0.42, .g = 0.78, .b = 0.98, .a = 1.0 },
            .none => .{ .r = 0.55, .g = 0.60, .b = 0.68, .a = 0.95 },
        };
        const action_hint: []const u8 = switch (self.drag_target_kind) {
            .player_valid => "Release: USE item",
            .player_invalid => "Cannot use here",
            .world => "Release: DROP ground",
            .slot => "Release: MOVE / MERGE",
            .none => "Drag to player or map",
        };

        try cmds.append(allocator, .{ .rounded_rect = .{
            .x = gx,
            .y = gy,
            .width = card_w,
            .height = card_h,
            .color = .{ .r = 0.11, .g = 0.15, .b = 0.22, .a = 0.94 },
            .border_color = border_col,
            .border_widths = .{ 1.5, 1.5, 1.5, 1.5 },
            .corner_radii = .{ 4, 4, 4, 4 },
        } });
        try cmds.append(allocator, .{ .text = .{
            .x = gx + 8.0,
            .y = gy + 6.0,
            .content = self.drag_label_buf[0..self.drag_label_len],
            .color = .{ .r = 0.96, .g = 0.98, .b = 1.0, .a = 1.0 },
            .scale = 1.65,
        } });
        try cmds.append(allocator, .{ .text = .{
            .x = gx + 8.0,
            .y = gy + 25.0,
            .content = action_hint,
            .color = border_col,
            .scale = 1.35,
        } });
    }

    fn processBackpackDragDrop(
        self: *HudUi,
        input: *window.InputService,
        inv: *inventory.Inventory,
        catalog: ?*const inventory.ItemCatalog,
        surv_stats: *survival.SurvivalStats,
        hp: *i32,
        max_hp: i32,
        player_screen: ?[2]f32,
        actions: *FrameActions,
    ) !void {
        if (!self.bag_open) return;

        const mx = input.mouse_x;
        const my = input.mouse_y;
        const ui_hit = self.hitTestBackpack(mx, my);
        const resolved_target = self.resolveDragTarget(mx, my, ui_hit, player_screen);

        if (input.wasMouseClicked(.left)) {
            if (ui_hit) |nid| {
                if (self.slotIndexForNode(nid)) |slot_i| {
                    self.selected_slot = slot_i;
                    if (inv.slots[slot_i]) |stk| {
                        const name = if (catalog) |c| (if (c.find(stk.item_id)) |d| d.name else stk.item_id) else stk.item_id;
                        const lbl = std.fmt.bufPrint(&self.drag_label_buf, "{s} x{d}", .{ shortItemLabel(name), stk.count }) catch name;
                        self.drag_label_len = lbl.len;
                        // `beginDrag` arms `DragDropState`; `threshold_met` flips true once pointer moves >= 4px.
                        self.drag_drop.beginDrag(self.slot_nodes[slot_i], .{
                            .kind = 1,
                            .source_slot = @intCast(slot_i),
                            .count = stk.count,
                        }, mx, my);
                    }
                }
            }
        }

        if (input.isMouseDown(.left) and self.drag_drop.active) {
            self.drag_drop.updateDrag(mx, my, resolved_target);
            self.drag_target_kind = self.classifyTarget(resolved_target, inv, catalog);
        } else if (!self.drag_drop.active) {
            self.drag_target_kind = .none;
        }

        if (input.wasMouseReleased(.left) and self.drag_drop.active) {
            defer self.drag_target_kind = .none;
            if (!self.drag_drop.threshold_met) {
                self.drag_drop.cancelDrag();
                return;
            }
            const payload = self.drag_drop.payload;
            const src_slot: usize = payload.source_slot;
            if (resolved_target) |target_nid| {
                const vctx = DropValidatorCtx{ .ui = self, .inv = inv, .catalog = catalog };
                if (self.drag_drop.drop(self.tree, target_nid, validateDrop, @constCast(&vctx))) {
                    if (self.slotIndexForNode(target_nid)) |dst_i| {
                        if (inv.moveOrSwapSlot(src_slot, dst_i)) {
                            self.selected_slot = dst_i;
                            actions.notice = "moved item";
                        }
                    } else if (std.meta.eql(target_nid, self.player_drop_target)) {
                        if (catalog) |cat| {
                            if (inv.useSlot(src_slot, cat, surv_stats, hp, max_hp)) |used_id| {
                                actions.notice = used_id;
                            }
                        }
                    } else if (std.meta.eql(target_nid, self.world_drop_target)) {
                        if (inv.dropOneFromSlot(src_slot)) |drop_id| {
                            actions.dropped_item_id = drop_id;
                            actions.drop_screen_x = mx;
                            actions.drop_screen_y = my;
                            actions.notice = "dropped item";
                        }
                    }
                } else {
                    actions.notice = "cannot use item";
                }
            } else {
                self.drag_drop.cancelDrag();
            }
        }
    }

    fn syncSurvivalHud(
        self: *HudUi,
        clock: *const survival.WorldClock,
        ortho_mode: bool,
        hp: i32,
        max_hp: i32,
        surv_stats: *const survival.SurvivalStats,
        stamina: f32,
        crates_collected: u32,
        total_crates: u32,
        score: u32,
        extracted: bool,
        defeated: bool,
        notice: []const u8,
    ) !void {
        var buf: [96]u8 = undefined;

        const hour_int: u32 = @intFromFloat(@floor(clock.hour_of_day));
        const cam_tag = if (ortho_mode) "Iso" else "Persp";
        const c_txt = std.fmt.bufPrint(&buf, "Day {d}  {d:0>2}:00 | {s} Camera", .{ clock.day, hour_int, cam_tag }) catch "";
        try self.tree.setText(self.clock_label, c_txt);

        const bleed_tag = if (surv_stats.bleeding) "  [BLEED]" else "";
        const hp_txt = std.fmt.bufPrint(&buf, "HP {d}/{d}{s}", .{ hp, max_hp, bleed_tag }) catch "";
        try self.tree.setText(self.hp_label, hp_txt);
        const hp_ratio = @as(f32, @floatFromInt(@max(0, hp))) / @as(f32, @floatFromInt(@max(1, max_hp)));
        ui_plume.display.setProgress(self.tree, self.hp_bar, hp_ratio);
        self.setBarColor(self.hp_bar, if (surv_stats.bleeding or hp_ratio < 0.35)
            .{ .r = 0.94, .g = 0.28, .b = 0.30, .a = 1.0 }
        else
            .{ .r = 0.24, .g = 0.82, .b = 0.48, .a = 1.0 });

        const hng_i: u32 = @intFromFloat(@max(0.0, surv_stats.hunger));
        try self.tree.setText(self.hunger_label, std.fmt.bufPrint(&buf, "Hunger {d}%", .{hng_i}) catch "");
        ui_plume.display.setProgress(self.tree, self.hunger_bar, surv_stats.hunger / 100.0);

        const thr_i: u32 = @intFromFloat(@max(0.0, surv_stats.thirst));
        try self.tree.setText(self.thirst_label, std.fmt.bufPrint(&buf, "Thirst {d}%", .{thr_i}) catch "");
        ui_plume.display.setProgress(self.tree, self.thirst_bar, surv_stats.thirst / 100.0);

        const stam_i: u32 = @intFromFloat(@max(0.0, stamina));
        try self.tree.setText(self.stamina_label, std.fmt.bufPrint(&buf, "Stamina {d}%", .{stam_i}) catch "");
        ui_plume.display.setProgress(self.tree, self.stamina_bar, stamina / 100.0);

        const state_tag = if (extracted) "  EXTRACTED!" else if (defeated) "  DOWNED!" else "";
        const obj_txt = std.fmt.bufPrint(&buf, "Crates {d}/{d}   Score {d}{s}", .{ crates_collected, total_crates, score, state_tag }) catch "";
        try self.tree.setText(self.objective_label, obj_txt);

        const note_txt = if (notice.len > 0)
            std.fmt.bufPrint(&buf, "Event: {s}", .{notice}) catch ""
        else
            "Drag backpack items to swap, use, or drop.";
        try self.tree.setText(self.notice_label, note_txt);
    }

    fn syncBackpackVisuals(
        self: *HudUi,
        inv: *const inventory.Inventory,
        catalog: ?*const inventory.ItemCatalog,
        hit_nid: ?ui_core.UiNodeId,
    ) !void {
        var buf: [96]u8 = undefined;
        const total_w = inv.totalWeight(catalog orelse &inventory.ItemCatalog{ .allocator = self.tree.allocator, .items = &.{} });
        const w_txt = std.fmt.bufPrint(&buf, "Weight: {d:.1} / {d:.1} kg", .{ total_w, inv.max_weight }) catch "";
        try self.tree.setText(self.weight_label, w_txt);

        const active_drag = self.drag_drop.active and self.drag_drop.threshold_met;

        for (0..MAX_SLOTS) |i| {
            const slot_idx = self.tree.resolveId(self.slot_nodes[i]) orelse continue;
            const slot_node = &self.tree.nodes.items[slot_idx];
            const is_drag_src = active_drag and self.drag_drop.payload.source_slot == i;
            const is_selected = self.selected_slot != null and self.selected_slot.? == i;
            const is_hover = hit_nid != null and std.meta.eql(hit_nid.?, self.slot_nodes[i]);

            if (inv.slots[i]) |stk| {
                const def = if (catalog) |c| c.find(stk.item_id) else null;
                const full_name = if (def) |d| d.name else stk.item_id;
                try self.tree.setText(self.slot_titles[i], shortItemLabel(full_name));
                const qty_txt = std.fmt.bufPrint(&buf, "x{d}", .{stk.count}) catch "";
                try self.tree.setText(self.slot_counts[i], qty_txt);

                const cat_col = categoryColor(if (def) |d| d.category else .material);
                slot_node.style.bg_color = .{
                    .r = cat_col.r * 0.24 + 0.08,
                    .g = cat_col.g * 0.24 + 0.08,
                    .b = cat_col.b * 0.24 + 0.10,
                    .a = if (is_drag_src) 0.45 else 0.95,
                };
                slot_node.style.border_color = if (active_drag and is_hover)
                    .{ .r = 0.40, .g = 0.90, .b = 0.56, .a = 1.0 }
                else if (is_selected or is_hover)
                    .{ .r = 0.96, .g = 0.88, .b = 0.45, .a = 1.0 }
                else
                    cat_col;
            } else {
                try self.tree.setText(self.slot_titles[i], "-");
                try self.tree.setText(self.slot_counts[i], "empty");
                slot_node.style.bg_color = .{ .r = 0.12, .g = 0.14, .b = 0.18, .a = 0.85 };
                slot_node.style.border_color = if (active_drag and is_hover)
                    .{ .r = 0.40, .g = 0.90, .b = 0.56, .a = 1.0 }
                else if (is_selected)
                    .{ .r = 0.65, .g = 0.72, .b = 0.82, .a = 0.95 }
                else
                    .{ .r = 0.25, .g = 0.29, .b = 0.36, .a = 0.85 };
            }
        }

        // Update inspector line for hovered or selected item.
        const inspect_idx = if (hit_nid) |nid|
            self.slotIndexForNode(nid) orelse self.selected_slot
        else
            self.selected_slot;

        if (inspect_idx) |si| {
            if (inv.slots[si]) |stk| {
                const def = if (catalog) |c| c.find(stk.item_id) else null;
                const info = if (def) |d| switch (d.category) {
                    .food => std.fmt.bufPrint(&buf, "{s}: +{d:.0} Hunger ({d:.1} kg)", .{ d.name, d.hunger_restore, d.weight }) catch d.name,
                    .drink => std.fmt.bufPrint(&buf, "{s}: +{d:.0} Thirst ({d:.1} kg)", .{ d.name, d.thirst_restore, d.weight }) catch d.name,
                    .medical => std.fmt.bufPrint(&buf, "{s}: +{d} HP ({d:.1} kg)", .{ d.name, d.heal, d.weight }) catch d.name,
                    .material, .objective => std.fmt.bufPrint(&buf, "{s}: Material ({d:.1} kg)", .{ d.name, d.weight }) catch d.name,
                } else stk.item_id;
                try self.tree.setText(self.inspect_label, info);
                return;
            }
        }
        try self.tree.setText(self.inspect_label, "Drag: slot, player (Use), or world (Drop)");
    }

    fn resolveDragTarget(
        self: *const HudUi,
        mx: f32,
        my: f32,
        ui_hit: ?ui_core.UiNodeId,
        player_screen: ?[2]f32,
    ) ?ui_core.UiNodeId {
        if (ui_hit) |nid| {
            if (self.slotIndexForNode(nid) != null) return nid;
            return null;
        }
        // Prevent accidental world drops when releasing on panel headers, gaps, or HUD bars.
        if (self.pointInAnyPane(mx, my)) return null;

        if (player_screen) |ps| {
            const dx = mx - ps[0];
            const dy = my - ps[1];
            if (dx * dx + dy * dy <= PLAYER_USE_RADIUS_PX * PLAYER_USE_RADIUS_PX) {
                return self.player_drop_target;
            }
        }
        return self.world_drop_target;
    }

    fn pointInAnyPane(self: *const HudUi, mx: f32, my: f32) bool {
        if (self.tree.nodes.items[self.status_root].layout.contains(mx, my)) return true;
        if (self.tree.nodes.items[self.action_root].layout.contains(mx, my)) return true;
        if (self.bag_open and self.tree.nodes.items[self.inv_root].layout.contains(mx, my)) return true;
        return false;
    }

    fn classifyTarget(
        self: *const HudUi,
        target: ?ui_core.UiNodeId,
        inv: *const inventory.Inventory,
        catalog: ?*const inventory.ItemCatalog,
    ) DragTargetKind {
        const nid = target orelse return .none;
        if (self.slotIndexForNode(nid) != null) return .slot;
        if (std.meta.eql(nid, self.world_drop_target)) return .world;
        if (std.meta.eql(nid, self.player_drop_target)) {
            const vctx = DropValidatorCtx{ .ui = self, .inv = inv, .catalog = catalog };
            return if (validateDrop(@constCast(&vctx), self.drag_drop.payload, nid)) .player_valid else .player_invalid;
        }
        return .none;
    }

    fn hitTestBackpack(self: *const HudUi, px: f32, py: f32) ?ui_core.UiNodeId {
        if (self.tree.hitTest(px, py)) |hit_idx| {
            return self.tree.idOf(hit_idx);
        }
        return null;
    }

    fn slotIndexForNode(self: *const HudUi, nid: ui_core.UiNodeId) ?usize {
        for (self.slot_nodes, 0..) |s, i| {
            if (std.meta.eql(s, nid)) return i;
        }
        return null;
    }

    fn setBarColor(self: *HudUi, pb: ui_plume.display.ProgressBarHandles, col: graphics.Color) void {
        if (self.tree.resolveId(pb.fill)) |idx| {
            self.tree.nodes.items[idx].style.bg_color = col;
        }
    }
};

/// `DropValidatorFn` enforcing which inventory drops are legal in `DragDropState`.
fn validateDrop(
    ctx_raw: ?*anyopaque,
    payload: ui_core.drag_drop.DragPayload,
    target_id: ui_core.UiNodeId,
) bool {
    if (payload.kind != 1) return false;
    const raw = ctx_raw orelse return false;
    const ctx: *const DropValidatorCtx = @ptrCast(@alignCast(raw));
    const src_idx: usize = payload.source_slot;
    const stk = inv_slot_item_helper(ctx.inv, src_idx) orelse return false;

    if (ctx.ui.slotIndexForNode(target_id)) |dst| {
        return dst != src_idx;
    }
    if (std.meta.eql(target_id, ctx.ui.world_drop_target)) {
        return true;
    }
    if (std.meta.eql(target_id, ctx.ui.player_drop_target)) {
        const cat = ctx.catalog orelse return false;
        const def = cat.find(stk.item_id) orelse return false;
        return def.category == .food or def.category == .drink or def.category == .medical;
    }
    return false;
}

fn inv_slot_item_helper(inv: *const inventory.Inventory, idx: usize) ?inventory.ItemStack {
    if (idx >= MAX_SLOTS) return null;
    return inv.slots[idx];
}

fn styledBar(
    tree: *ui_core.UiTree,
    parent: usize,
    th: *const ui_plume.UiTheme,
    width: f32,
    progress_0_1: f32,
    fill_col: graphics.Color,
) !ui_plume.display.ProgressBarHandles {
    const pb = try ui_plume.display.progressBar(tree, parent, th, .higher, progress_0_1);
    if (tree.resolveId(pb.track)) |t_idx| {
        tree.nodes.items[t_idx].style.width = width;
    }
    if (tree.resolveId(pb.fill)) |f_idx| {
        tree.nodes.items[f_idx].style.bg_color = fill_col;
    }
    return pb;
}

fn categoryColor(cat: data_loader.ItemCategory) graphics.Color {
    return switch (cat) {
        .objective => .{ .r = 0.96, .g = 0.75, .b = 0.24, .a = 1.0 },
        .food => .{ .r = 0.34, .g = 0.84, .b = 0.44, .a = 1.0 },
        .drink => .{ .r = 0.26, .g = 0.74, .b = 0.96, .a = 1.0 },
        .medical => .{ .r = 0.94, .g = 0.38, .b = 0.50, .a = 1.0 },
        .material => .{ .r = 0.72, .g = 0.76, .b = 0.82, .a = 1.0 },
    };
}

fn shortItemLabel(name: []const u8) []const u8 {
    return if (name.len > 9) name[0..9] else name;
}

test "headless UI drag-and-drop swaps slots, uses items on player, rejects material on player, and drops anywhere on screen" {
    const alloc = std.testing.allocator;
    const items = try data_loader.parseItemsJson(alloc,
        \\{"items": [
        \\  {"id": "bandage", "name": "Bandage", "category": "medical", "weight": 0.2, "heal": 25, "stops_bleeding": true},
        \\  {"id": "scrap_cloth", "name": "Cloth", "category": "material", "weight": 0.2}
        \\]}
    );
    var catalog = inventory.ItemCatalog{ .allocator = alloc, .items = items };
    defer catalog.deinit();

    var tree = ui_core.UiTree.init(alloc);
    defer tree.deinit();
    var mgr = ui_widgets.WidgetManager.init(alloc);
    defer mgr.deinit();
    const th = ui_plume.UiTheme.initDark();

    var ui = try HudUi.init(&tree, &mgr, &th, "Sector Test");
    tree.layoutTree(1280.0, 720.0);

    var inv = inventory.Inventory{};
    inv.slots[0] = .{ .item_id = catalog.find("bandage").?.id, .count = 2 };
    inv.slots[1] = .{ .item_id = catalog.find("scrap_cloth").?.id, .count = 1 };

    var surv = survival.SurvivalStats{ .bleeding = true };
    var hp: i32 = 60;
    const clock = survival.WorldClock{};
    const player_px: [2]f32 = .{ 640.0, 360.0 };
    var inp = window.InputService{};

    // Helper to get center coordinates of a UI node from its computed layout rect.
    const centerOf = struct {
        fn get(t: *const ui_core.UiTree, nid: ui_core.UiNodeId) struct { x: f32, y: f32 } {
            const r = t.nodes.items[t.resolveId(nid).?].layout;
            return .{ .x = r.x + r.width * 0.5, .y = r.y + r.height * 0.5 };
        }
    }.get;

    // 1. Drag Bandage from slot 0 onto slot 3 (empty) -> moves stack.
    const s0 = centerOf(&tree, ui.slot_nodes[0]);
    const s3 = centerOf(&tree, ui.slot_nodes[3]);

    inp.beginFrame();
    inp.injectMouseMove(s0.x, s0.y);
    inp.injectMouseButton(.left, true);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);

    inp.beginFrame();
    inp.injectMouseMove(s3.x, s3.y);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    try std.testing.expect(ui.drag_drop.active and ui.drag_drop.threshold_met);

    inp.beginFrame();
    inp.injectMouseButton(.left, false);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    try std.testing.expect(!ui.drag_drop.active);
    try std.testing.expect(inv.slots[0] == null);
    try std.testing.expectEqualStrings("bandage", inv.slots[3].?.item_id);

    // 2. Drag Bandage from slot 3 onto the survivor's projected position -> heals +25 HP and stops bleeding.
    inp.beginFrame();
    inp.injectMouseMove(s3.x, s3.y);
    inp.injectMouseButton(.left, true);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    inp.beginFrame();
    inp.injectMouseMove(player_px[0], player_px[1]);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    inp.beginFrame();
    inp.injectMouseButton(.left, false);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    try std.testing.expectEqual(@as(i32, 85), hp);
    try std.testing.expect(!surv.bleeding);
    try std.testing.expectEqual(@as(u32, 1), inv.slots[3].?.count);

    // 3. Drag Scrap Cloth (material) onto the survivor -> rejected cleanly (stays in bag).
    const s1 = centerOf(&tree, ui.slot_nodes[1]);
    inp.beginFrame();
    inp.injectMouseMove(s1.x, s1.y);
    inp.injectMouseButton(.left, true);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    inp.beginFrame();
    inp.injectMouseMove(player_px[0], player_px[1]);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    inp.beginFrame();
    inp.injectMouseButton(.left, false);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    try std.testing.expectEqualStrings("scrap_cloth", inv.slots[1].?.item_id);

    // 4. Drag Scrap Cloth anywhere onto open screen/world -> removes item and emits drop coordinates.
    inp.beginFrame();
    inp.injectMouseMove(s1.x, s1.y);
    inp.injectMouseButton(.left, true);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    inp.beginFrame();
    inp.injectMouseMove(220.0, 500.0);
    _ = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    inp.beginFrame();
    inp.injectMouseButton(.left, false);
    const drop_res = try ui.update(&inp, null, 1280.0, 720.0, 16.6, &inv, &catalog, &surv, &hp, 100, 100.0, &clock, true, 0, 1, 0, false, false, "", player_px);
    try std.testing.expectEqualStrings("scrap_cloth", drop_res.dropped_item_id.?);
    try std.testing.expectApproxEqAbs(@as(f32, 220.0), drop_res.drop_screen_x, 0.1);
    try std.testing.expect(inv.slots[1] == null);
}
