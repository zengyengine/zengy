//! Comprehensive headless tests for Phase 1 UI Framework Evolution.

const std = @import("std");
const engine = @import("engine");
const ui_core = @import("ui_core");
const graphics = @import("graphics");

test "Grid layout, col_span, 9-point anchors, and multi-aspect DPI viewport updates" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const grid_root = try tree.createNode(null, .{
        .id = "grid_root",
        .kind = .panel,
        .style = .{
            .width_spec = .{ .px = 260 },
            .height_spec = .{ .px = 200 },
            .padding = 10,
            .layout_mode = .grid,
            .grid = .{ .columns = 4, .column_gap = 8, .row_gap = 6, .cell_height = 40 },
        },
    });
    const s0 = try tree.createNode(grid_root, .{ .id = "s0", .kind = .button, .style = .{ .col_span = 2, .min_height = 40 } });
    const s1 = try tree.createNode(grid_root, .{ .id = "s1", .kind = .button, .style = .{ .min_height = 40 } });
    const s2 = try tree.createNode(grid_root, .{ .id = "s2", .kind = .button, .style = .{ .min_height = 40 } });

    const badge = try tree.createNode(null, .{
        .id = "badge",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .layer = .overlay,
            .anchor = .bottom_right,
            .width_spec = .{ .px = 100 },
            .height_spec = .{ .px = 30 },
            .min_height = 30,
        },
    });

    tree.setViewport(1280, 720, 2.0);
    tree.layoutIfDirty(1280, 720);
    try std.testing.expect(!tree.dirty.layout);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), tree.dpi_scale, 1e-6);

    // Inner width = 240, 3 gaps * 8 = 24 -> col_w = 54. Span 2 = 54*2 + 8 = 116.
    try std.testing.expectApproxEqAbs(@as(f32, 116.0), tree.nodes.items[s0].layout.width, 0.5);
    try std.testing.expect(tree.nodes.items[s1].layout.x > tree.nodes.items[s0].layout.x);
    try std.testing.expect(tree.nodes.items[s2].layout.x > tree.nodes.items[s1].layout.x);
    try std.testing.expectApproxEqAbs(@as(f32, 1180.0), tree.nodes.items[badge].layout.x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 690.0), tree.nodes.items[badge].layout.y, 0.5);

    // Resize to 800x600 updates anchor cleanly.
    tree.setViewport(800, 600, 1.0);
    tree.layoutIfDirty(800, 600);
    try std.testing.expectApproxEqAbs(@as(f32, 700.0), tree.nodes.items[badge].layout.x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 570.0), tree.nodes.items[badge].layout.y, 0.5);
}

test "DirtyFlags, setText, focus, and scroll preservation across data updates" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const list = try tree.createNode(null, .{
        .id = "list",
        .kind = .panel,
        .scrollable = true,
        .style = .{ .width_spec = .{ .px = 200 }, .height_spec = .{ .px = 80 }, .min_height = 80 },
    });
    const lbl = try tree.createNode(list, .{ .id = "lbl", .kind = .label, .text = "100g", .style = .{ .min_height = 60 } });
    const btn = try tree.createNode(list, .{ .id = "btn", .kind = .button, .text = "Buy", .focusable = true, .style = .{ .min_height = 60 } });

    tree.nodes.items[list].scroll_y = 25.0;
    tree.focused_node = btn;
    tree.nodes.items[btn].focused = true;

    tree.layoutIfDirty(800, 600);
    try std.testing.expect(!tree.dirty.layout);

    // Setting same text does not re-dirty layout.
    try tree.setText(lbl, "100g");
    try std.testing.expect(!tree.dirty.layout);

    // Updating text preserves focus & scroll while marking layout dirty.
    try tree.setText(lbl, "250g");
    try std.testing.expect(tree.dirty.layout);
    tree.layoutIfDirty(800, 600);
    try std.testing.expectEqual(@as(?usize, btn), tree.focused_node);
    try std.testing.expectApproxEqAbs(@as(f32, 25.0), tree.nodes.items[list].scroll_y, 0.01);
}

test "FocusStack modal restore, directional navigation, inputConsumed, and TooltipState" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const row = try tree.createNode(null, .{
        .id = "row",
        .kind = .panel,
        .style = .{ .direction = .row, .width_spec = .{ .px = 300 }, .height_spec = .{ .px = 60 }, .min_height = 60 },
    });
    const b1 = try tree.createNode(row, .{ .id = "b1", .kind = .button, .focusable = true, .style = .{ .width_spec = .{ .px = 100 }, .min_height = 40 } });
    const b2 = try tree.createNode(row, .{ .id = "b2", .kind = .button, .focusable = true, .style = .{ .width_spec = .{ .px = 100 }, .min_height = 40 } });

    const modal = try tree.createNode(null, .{
        .id = "modal",
        .kind = .panel,
        .style = .{ .layer = .modal, .visible = false, .width_spec = .{ .px = 200 }, .height_spec = .{ .px = 120 }, .min_height = 120 },
    });
    const m_btn = try tree.createNode(modal, .{ .id = "m_btn", .kind = .button, .focusable = true, .style = .{ .min_height = 40 } });

    tree.layoutTree(800, 600);
    try std.testing.expect(!ui_core.focus.inputConsumed(&tree));
    try std.testing.expectEqual(@as(?usize, b2), ui_core.focus.navigateDirectional(&tree, b1, .right));
    try std.testing.expectEqual(@as(?usize, b1), ui_core.focus.navigateDirectional(&tree, b2, .left));

    var stack: ui_core.focus.FocusStack = .{};
    defer stack.deinit(std.testing.allocator);

    try stack.pushModal(std.testing.allocator, tree.idOf(modal).?, tree.idOf(b2).?);
    tree.nodes.items[modal].style.visible = true;
    tree.layoutTree(800, 600);
    try std.testing.expect(ui_core.focus.inputConsumed(&tree));
    // Navigation while modal is open stays trapped inside modal.
    try std.testing.expectEqual(@as(?usize, m_btn), ui_core.focus.navigateDirectional(&tree, null, .down));

    const restored = stack.popModal().?;
    try std.testing.expectEqual(@as(?usize, b2), tree.resolveId(restored));

    var tip = ui_core.focus.TooltipState{ .delay_s = 0.5 };
    const b1_id = tree.idOf(b1).?;
    tip.update(b1_id, 0.25, 780, 590, 120, 40, 800, 600);
    try std.testing.expect(!tip.visible);
    tip.update(b1_id, 0.30, 780, 590, 120, 40, 800, 600);
    try std.testing.expect(tip.visible);
    try std.testing.expect(tip.x + 120.0 <= 800.0);
    try std.testing.expect(tip.y + 40.0 <= 600.0);
}

test "DragDropState validates transaction and cancels on target destruction" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const slot_a = try tree.createNode(null, .{ .id = "slot_a", .kind = .button });
    const slot_b = try tree.createNode(null, .{ .id = "slot_b", .kind = .button });
    const id_a = tree.idOf(slot_a).?;
    const id_b = tree.idOf(slot_b).?;

    const Validator = struct {
        fn allowEven(ctx: ?*anyopaque, payload: ui_core.drag_drop.DragPayload, _: ui_core.UiNodeId) bool {
            _ = ctx;
            return (payload.item_id % 2) == 0;
        }
    };

    var dd: ui_core.drag_drop.DragDropState = .{};
    dd.beginDrag(id_a, .{ .item_id = 3, .count = 5 }, 10, 10);
    dd.updateDrag(20, 20, id_b);
    try std.testing.expect(!dd.drop(&tree, id_b, Validator.allowEven, null));
    try std.testing.expect(!dd.active);

    // Cancel automatically when hovered target is destroyed.
    dd.beginDrag(id_a, .{ .item_id = 4, .count = 2 }, 10, 10);
    dd.updateDrag(20, 20, id_b);
    tree.removeSubtree(slot_b);
    dd.validateAlive(&tree);
    try std.testing.expect(!dd.active);
}

test "UTF-8 Portuguese wrapping, invalid UTF-8 tolerance, rich text escaping, and localization" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(std.testing.allocator);

    try tree.wrapText(std.testing.allocator, "Olá! Maçã e Pão de Açúcar custam 50 moedas.", 80.0, 2.0, &lines);
    try std.testing.expect(lines.items.len >= 2);

    // Malformed UTF-8 bytes must not fail or infinite-loop.
    lines.clearRetainingCapacity();
    const bad_utf8 = "bad\xFF\xFEtext";
    try tree.wrapText(std.testing.allocator, bad_utf8, 25.0, 2.0, &lines);
    try std.testing.expect(lines.items.len >= 1);

    var spans: std.ArrayList(ui_core.rich_text.RichTextSpan) = .empty;
    defer spans.deinit(std.testing.allocator);
    try ui_core.rich_text.parseRichText(std.testing.allocator, "[color=#FFAA00]Gold[/color] [icon=coin] [color=bad]raw\nnext", &spans);
    try std.testing.expect(spans.items.len >= 5);
    try std.testing.expectEqualStrings("coin", spans.items[2].icon);

    var loc = try ui_core.localization.LocalizationTable.init(std.testing.allocator, "pt-BR", "en");
    defer loc.deinit();
    try loc.setLocale("en");
    try loc.setLocale("pt-BR");
    try loc.put("en", "shop.buy", "Buy {item} for {price}g");
    try loc.put("pt-BR", "greet", "Olá, {name}!");

    const pt_msg = try loc.format(std.testing.allocator, "greet", &.{.{ .name = "name", .value = "Fazendeiro" }});
    defer std.testing.allocator.free(pt_msg);
    try std.testing.expectEqualStrings("Olá, Fazendeiro!", pt_msg);

    // Fallback to "en" when key missing in "pt-BR".
    const fb_msg = try loc.format(std.testing.allocator, "shop.buy", &.{
        .{ .name = "item", .value = "Regador" },
        .{ .name = "price", .value = "120" },
    });
    defer std.testing.allocator.free(fb_msg);
    try std.testing.expectEqualStrings("Buy Regador for 120g", fb_msg);
}

test "VirtualGridWindow handles 10,000 items with bounded visible widgets & BindingStore two-way safety" {
    const win = ui_core.binding.VirtualGridWindow.compute(10_000, 5, 48.0, 480.0, 240.0, 1);
    const visible_count = win.end_index - win.start_index;
    try std.testing.expect(visible_count > 0 and visible_count <= 40);
    try std.testing.expectApproxEqAbs(@as(f32, 96_000.0), win.total_content_height, 0.1);

    var store = ui_core.binding.BindingStore.init(std.testing.allocator);
    defer store.deinit();
    try std.testing.expect(try store.set("money", .{ .int_ = 500 }));
    try std.testing.expect(!(try store.set("money", .{ .int_ = 500 }))); // no spurious revision bump
    try std.testing.expectEqual(@as(u64, 1), store.revision("money"));
    try std.testing.expect(try store.set("money", .{ .int_ = 750 }));
    try std.testing.expectEqual(@as(u64, 2), store.revision("money"));
}

test "UiTransition easing, reduced_motion, cancellation, and world_anchor projection" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const p = try tree.createNode(null, .{ .id = "p", .kind = .panel });
    const p_id = tree.idOf(p).?;

    var mgr = ui_core.transitions.TransitionManager.init(std.testing.allocator);
    defer mgr.deinit();

    try mgr.start(.{
        .node = p_id,
        .duration_s = 0.5,
        .from_alpha = 0.0,
        .to_alpha = 1.0,
        .to_color = .{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 1.0 },
    });
    mgr.step(&tree, 0.25);
    try std.testing.expectEqual(@as(usize, 1), mgr.items.items.len);
    mgr.step(&tree, 0.30);
    try std.testing.expectEqual(@as(usize, 0), mgr.items.items.len);

    // Identity column-major matrix checks projection, behind camera, outside viewport, occluded.
    const id_mat = [16]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    };
    const center = ui_core.world_anchor.projectWorldAnchor(.{ 0.0, 0.0, 0.5 }, id_mat, 1280, 720, false);
    try std.testing.expect(center.visible);
    try std.testing.expectApproxEqAbs(@as(f32, 640.0), center.x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 360.0), center.y, 0.5);

    const occ = ui_core.world_anchor.projectWorldAnchor(.{ 0.0, 0.0, 0.5 }, id_mat, 1280, 720, true);
    try std.testing.expect(!occ.visible);

    const behind = ui_core.world_anchor.projectWorldAnchor(.{ 0.0, 0.0, -2.0 }, id_mat, 1280, 720, false);
    try std.testing.expect(!behind.visible);
}

test "Integrated UI fixture: HUD, 40-slot inventory grid + container drag/drop, list, dialogue, pause modal" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    var store = ui_core.binding.BindingStore.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.set("hp", .{ .int_ = 100 });
    _ = try store.set("energy", .{ .int_ = 85 });
    _ = try store.set("money", .{ .int_ = 420 });
    _ = try store.set("time", .{ .text_ = "08:30" });

    // 1. HUD
    const hud = try tree.createNode(null, .{
        .id = "hud",
        .kind = .panel,
        .style = .{ .position = .absolute, .anchor = .top_left, .width_spec = .{ .px = 320 }, .height_spec = .{ .px = 40 }, .min_height = 40 },
    });
    _ = try tree.createNode(hud, .{ .id = "hud_time", .kind = .label, .text = store.get("time").?.text_ });

    // 2. 40-slot backpack (8x5 grid) + Chest drop target
    const backpack = try tree.createNode(null, .{
        .id = "backpack",
        .kind = .panel,
        .style = .{
            .layout_mode = .grid,
            .grid = .{ .columns = 8, .column_gap = 4, .row_gap = 4, .cell_width = 40, .cell_height = 40 },
            .width_spec = .{ .px = 380 },
            .height_spec = .{ .px = 240 },
        },
    });
    var slots: [40]usize = undefined;
    for (0..40) |i| {
        var name_buf: [24]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "slot_{d}", .{i});
        slots[i] = try tree.createNode(backpack, .{ .id = name, .kind = .button, .focusable = true, .style = .{ .min_height = 40 } });
    }
    const chest_slot = try tree.createNode(null, .{ .id = "chest_0", .kind = .button, .focusable = true, .style = .{ .width_spec = .{ .px = 48 }, .min_height = 48 } });

    var inv: [40]u64 = @splat(0);
    inv[0] = 99; // Turnip seed
    var chest: u64 = 0;
    const MockTransfer = struct {
        chest_ptr: *u64,
        inv_ptr: *[40]u64,
        fn accept(ctx: ?*anyopaque, payload: ui_core.drag_drop.DragPayload, _: ui_core.UiNodeId) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.inv_ptr[payload.source_slot] != payload.item_id) return false;
            self.chest_ptr.* = payload.item_id;
            self.inv_ptr[payload.source_slot] = 0;
            return true;
        }
    };
    var xfer = MockTransfer{ .chest_ptr = &chest, .inv_ptr = &inv };
    var dd: ui_core.drag_drop.DragDropState = .{};
    dd.beginDrag(tree.idOf(slots[0]).?, .{ .source_slot = 0, .item_id = 99 }, 15, 15);
    try std.testing.expect(dd.drop(&tree, tree.idOf(chest_slot).?, MockTransfer.accept, &xfer));
    try std.testing.expectEqual(@as(u64, 99), chest);
    try std.testing.expectEqual(@as(u64, 0), inv[0]);

    // 3. Dialogue + Pause modal cycle (repeated open/close without leaking)
    const pause_modal = try tree.createNode(null, .{
        .id = "pause_modal",
        .kind = .panel,
        .style = .{ .layer = .modal, .anchor = .center, .visible = false, .width_spec = .{ .px = 260 }, .height_spec = .{ .px = 180 }, .min_height = 180 },
    });
    const resume_btn = try tree.createNode(pause_modal, .{ .id = "resume", .kind = .button, .text = "Resume", .focusable = true });

    var focus_stack: ui_core.focus.FocusStack = .{};
    defer focus_stack.deinit(std.testing.allocator);

    for (0..10) |_| {
        try focus_stack.pushModal(std.testing.allocator, tree.idOf(pause_modal).?, tree.idOf(slots[2]).?);
        tree.nodes.items[pause_modal].style.visible = true;
        tree.layoutTree(1280, 720);
        try std.testing.expect(ui_core.focus.inputConsumed(&tree));
        try std.testing.expectEqual(@as(?usize, resume_btn), ui_core.focus.navigateDirectional(&tree, null, .down));
        _ = focus_stack.popModal();
        tree.nodes.items[pause_modal].style.visible = false;
    }

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    tree.layoutTree(1280, 720);
    try tree.paint(std.testing.allocator, &cmds);
    try std.testing.expect(cmds.items.len > 40);
}

test "UiTree: pressed/disabled states, hierarchical opacity, shadow, and transform hit-testing" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const parent = try tree.createNode(null, .{
        .id = "card",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .left = 10,
            .top = 10,
            .width_spec = .{ .px = 200 },
            .height_spec = .{ .px = 100 },
            .opacity = 0.5,
            .shadow = .{ .offset_x = 2, .offset_y = 4, .spread = 1, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.8 } },
        },
    });
    const btn = try tree.createNode(parent, .{
        .id = "btn",
        .kind = .button,
        .text = "Go",
        .style = .{
            .width_spec = .{ .px = 80 },
            .height_spec = .{ .px = 40 },
            .min_height = 40,
            .bg_color = .{ .r = 0.1, .g = 0.2, .b = 0.3, .a = 1.0 },
            .pressed_bg_color = .{ .r = 0.9, .g = 0.1, .b = 0.1, .a = 1.0 },
            .disabled_bg_color = .{ .r = 0.4, .g = 0.4, .b = 0.4, .a = 1.0 },
            .opacity = 0.5,
            .pressed_offset_y = 2.0,
            .transform = .{ .translate_x = 50.0, .translate_y = 0.0 },
        },
    });

    tree.layoutTree(800, 600);

    // Hit-test should account for translate_x = 50.
    const btn_layout = tree.nodes.items[btn].layout;
    try std.testing.expectEqual(@as(?usize, btn), tree.hitTest(btn_layout.x + 50.0 + 10.0, btn_layout.y + 10.0));

    tree.nodes.items[btn].pressed = true;
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);

    // Expect shadow rounded_rect + card rect + btn rect (pressed color * 0.25 opacity).
    var saw_pressed = false;
    for (cmds.items) |cmd| {
        if (cmd == .rect and cmd.rect.color.r > 0.85) {
            try std.testing.expectApproxEqAbs(@as(f32, 0.25), cmd.rect.color.a, 0.01);
            saw_pressed = true;
        }
    }
    try std.testing.expect(saw_pressed);

    tree.nodes.items[btn].disabled = true;
    cmds.clearRetainingCapacity();
    try tree.paint(std.testing.allocator, &cmds);
    var saw_disabled = false;
    for (cmds.items) |cmd| {
        if (cmd == .rect and @abs(cmd.rect.color.r - 0.4) < 0.01) {
            saw_disabled = true;
        }
    }
    try std.testing.expect(saw_disabled);
}

test "UiTree: nine-slice emits 9 image quads" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    _ = try tree.createNode(null, .{
        .id = "panel_9s",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .width_spec = .{ .px = 120 },
            .height_spec = .{ .px = 80 },
            .nine_slice = .{ .left = 8, .top = 8, .right = 8, .bottom = 8, .tex_w = 32, .tex_h = 32 },
            .texture_region = .{ .texture_id = 42, .u0 = 0, .v0 = 0, .u1 = 1, .v1 = 1 },
        },
    });
    tree.layoutTree(800, 600);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);

    var img_count: usize = 0;
    for (cmds.items) |cmd| {
        if (cmd == .image and cmd.image.texture_id == 42) img_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 9), img_count);
}

test "SpringSpec: converges to target" {
    var spring = ui_core.transitions.SpringSpec{ .value = 0.0, .target = 100.0 };
    for (0..180) |_| {
        _ = spring.step(1.0 / 60.0);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), spring.value, 0.05);
}

test "UiRouter and ToastQueue: screen stack push/pop and toast expiration" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const s1 = try tree.createNode(null, .{ .id = "screen_main", .kind = .panel, .style = .{ .visible = true } });
    const btn1 = try tree.createNode(s1, .{ .id = "btn_main", .kind = .button, .focusable = true });
    const s2 = try tree.createNode(null, .{ .id = "screen_sub", .kind = .panel, .style = .{ .visible = false } });

    var rtr = ui_core.router.UiRouter.init(std.testing.allocator);
    defer rtr.deinit();

    try rtr.push(&tree, tree.idOf(s1).?);
    tree.setFocus(btn1, true);
    try rtr.push(&tree, tree.idOf(s2).?);
    try std.testing.expect(!tree.nodes.items[s1].style.visible);
    try std.testing.expect(tree.nodes.items[s2].style.visible);

    _ = rtr.pop(&tree);
    try std.testing.expect(tree.nodes.items[s1].style.visible);
    try std.testing.expect(!tree.nodes.items[s2].style.visible);
    try std.testing.expectEqual(@as(?usize, btn1), tree.focused_node);

    var toasts = ui_core.router.ToastQueue.init(std.testing.allocator);
    defer toasts.deinit();
    _ = try toasts.push("Saved!", 1.0, 1);
    _ = try toasts.push("Item added", 2.5, 0);
    try std.testing.expectEqual(@as(usize, 2), toasts.items.items.len);
    toasts.step(1.2);
    try std.testing.expectEqual(@as(usize, 1), toasts.items.items.len);
}

test "LayoutMode.radial: arranges children around circle" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const radial = try tree.createNode(null, .{
        .id = "wheel",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .width_spec = .{ .px = 300 },
            .height_spec = .{ .px = 300 },
            .padding = 0,
            .layout_mode = .radial,
            .radial = .{ .radius = 100.0, .start_angle_rad = 0.0, .sweep_angle_rad = std.math.pi * 2.0 },
        },
    });
    const c0 = try tree.createNode(radial, .{ .id = "c0", .kind = .button, .style = .{ .width_spec = .{ .px = 20 }, .height_spec = .{ .px = 20 }, .min_height = 20 } });
    const c1 = try tree.createNode(radial, .{ .id = "c1", .kind = .button, .style = .{ .width_spec = .{ .px = 20 }, .height_spec = .{ .px = 20 }, .min_height = 20 } });

    tree.layoutTree(300, 300);
    // c0 at angle 0 -> center (250, 150) => x = 240
    try std.testing.expectApproxEqAbs(@as(f32, 240.0), tree.nodes.items[c0].layout.x, 1.0);
    // c1 at angle pi -> center (50, 150) => x = 40
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), tree.nodes.items[c1].layout.x, 1.0);
}

test "UiTheme: presets apply semantic panel and button styles" {
    const dark = ui_core.theme.UiTheme.dark();
    const light = ui_core.theme.UiTheme.light();
    const hc = ui_core.theme.UiTheme.highContrast();

    var panel_style: ui_core.UiStyle = .{};
    dark.applyPanelStyle(&panel_style);
    try std.testing.expectEqual(dark.bg_surface.r, panel_style.bg_color.r);

    var btn_style: ui_core.UiStyle = .{};
    light.applyButtonStyle(&btn_style);
    try std.testing.expectEqual(light.accent.r, btn_style.bg_color.r);
    try std.testing.expectEqual(light.accent_hover.r, btn_style.hover_bg_color.?.r);

    try std.testing.expectEqual(@as(f32, 1.0), hc.border.r);
}

test "world_anchor: projectWorldAnchorClamped clamps off-screen anchors" {
    const id_mat = [16]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    };
    const in_view = ui_core.world_anchor.projectWorldAnchorClamped(id_mat, .{ 0.0, 0.0, 0.5 }, 1280, 720, 24);
    try std.testing.expect(in_view.on_screen);
    try std.testing.expect(!in_view.clamped);

    const off_right = ui_core.world_anchor.projectWorldAnchorClamped(id_mat, .{ 3.0, 0.0, 0.5 }, 1280, 720, 24);
    try std.testing.expect(!off_right.on_screen);
    try std.testing.expect(off_right.clamped);
    try std.testing.expectApproxEqAbs(@as(f32, 1280.0 - 24.0), off_right.x, 1.0);
}

fn customCanvasDraw(
    _: ?*anyopaque,
    rect: ui_core.Rect,
    out_cmds: *std.ArrayList(graphics.DrawCommand),
    allocator: std.mem.Allocator,
) anyerror!void {
    try out_cmds.append(allocator, .{
        .rect = .{
            .x = rect.x + 2,
            .y = rect.y + 2,
            .width = rect.width - 4,
            .height = 4,
            .color = .{ .r = 0.2, .g = 0.9, .b = 0.5, .a = 1.0 },
        },
    });
}

test "UiTree: rich_text spans, on_render callback, and UiTestHarness" {
    var h = ui_core.test_harness.UiTestHarness.init(std.testing.allocator, 800, 600);
    defer h.deinit();

    _ = try h.tree.createNode(null, .{
        .id = "rich_lbl",
        .kind = .label,
        .text = "HP: [color=#FF0000]100[/color]",
        .rich_text = true,
        .on_render = customCanvasDraw,
        .style = .{ .position = .absolute, .left = 10, .top = 10, .width_spec = .{ .px = 200 }, .height_spec = .{ .px = 40 } },
    });

    try h.assertVisible("rich_lbl");
    try h.hoverId("rich_lbl");

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try h.paint(&cmds);

    var text_cmds: usize = 0;
    var custom_rect = false;
    for (cmds.items) |cmd| {
        if (cmd == .text) text_cmds += 1;
        if (cmd == .rect and cmd.rect.color.g > 0.85 and cmd.rect.height == 4) custom_rect = true;
    }
    try std.testing.expectEqual(@as(usize, 2), text_cmds);
    try std.testing.expect(custom_rect);
}

test "UiTree: scrollbar emission, mask_char, and paintInspector" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tree = ui_core.UiTree.init(alloc);
    defer tree.deinit();

    const scroll = try tree.createNode(null, .{
        .id = "scroll_box",
        .kind = .panel,
        .scrollable = true,
        .style = .{ .position = .absolute, .left = 0, .top = 0, .width_spec = .{ .px = 200 }, .height_spec = .{ .px = 80 } },
    });
    _ = try tree.createNode(scroll, .{
        .id = "pw",
        .kind = .textbox,
        .text = "secret",
        .mask_char = '*',
        .style = .{ .height_spec = .{ .px = 160 }, .min_height = 160 },
    });

    tree.layoutTree(800, 600);
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    try tree.paint(alloc, &cmds);

    var masked = false;
    for (cmds.items) |cmd| {
        if (cmd == .text and std.mem.eql(u8, cmd.text.content, "******")) masked = true;
    }
    try std.testing.expect(masked);
    try std.testing.expect(cmds.items.len >= 4);

    cmds.clearRetainingCapacity();
    try tree.paintInspector(alloc, &cmds);
    try std.testing.expectEqual(@as(usize, 2), cmds.items.len);
}

test "UiTree: TextOverflow ellipsis/shrink_to_fit, text_shadow, viewport, and selectAll/copySelection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tree = ui_core.UiTree.init(alloc);
    defer tree.deinit();

    _ = try tree.createNode(null, .{
        .id = "ell",
        .kind = .label,
        .text = "VeryLongTitleThatShouldEllipsize",
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .width_spec = .{ .px = 100 },
            .height_spec = .{ .px = 30 },
            .text_overflow = .ellipsis,
            .text_shadow = .{ .offset_x = 1, .offset_y = 1 },
        },
    });
    _ = try tree.createNode(null, .{
        .id = "vp",
        .kind = .panel,
        .paint_extra = .{ .viewport = .{ .texture_id = 77 } },
        .style = .{ .position = .absolute, .left = 0, .top = 40, .width_spec = .{ .px = 128 }, .height_spec = .{ .px = 128 } },
    });
    const tb = try tree.createNode(null, .{
        .id = "tb",
        .kind = .textbox,
        .text = "hello",
        .focusable = true,
    });
    tree.setFocus(tb, true);
    try std.testing.expect(tree.selectAll());
    const copied = (try tree.copySelection(alloc)).?;
    try std.testing.expectEqualStrings("hello", copied);

    tree.layoutTree(800, 600);
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    try tree.paint(alloc, &cmds);

    var saw_ellipsis = false;
    var saw_vp = false;
    for (cmds.items) |cmd| {
        if (cmd == .text and std.mem.endsWith(u8, cmd.text.content, "...")) saw_ellipsis = true;
        if (cmd == .image and cmd.image.texture_id == 77) saw_vp = true;
    }
    try std.testing.expect(saw_ellipsis);
    try std.testing.expect(saw_vp);
}

test "Phase 1 hardening: BindingStore.set OOM safety (P0-02)" {
    const TestImpl = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var store = ui_core.binding.BindingStore.init(allocator);
            defer store.deinit();
            _ = try store.set("title", .{ .text_ = "initial" });
            _ = try store.set("title", .{ .text_ = "updated-longer-string" });
            _ = try store.set("count", .{ .int_ = 42 });
            try std.testing.expectEqualStrings("updated-longer-string", store.get("title").?.text_);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, TestImpl.run, .{});
}

test "Phase 1 hardening: VirtualGridWindow partial last row and NaN/Inf guards (P1-16)" {
    // scroll_y = 5, viewport = 20, row_height = 10 -> rows 0, 1, 2 are visible (y=0..30 overlaps 5..25)
    const win = ui_core.binding.VirtualGridWindow.compute(10, 1, 10.0, 5.0, 20.0, 0);
    try std.testing.expectEqual(@as(usize, 0), win.start_index);
    try std.testing.expectEqual(@as(usize, 3), win.end_index);

    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const safe_nan = ui_core.binding.VirtualGridWindow.compute(10, 1, nan, nan, 20.0, 0);
    try std.testing.expectEqual(@as(usize, 0), safe_nan.start_index);
    const safe_inf = ui_core.binding.VirtualGridWindow.compute(10, 1, 10.0, inf, inf, 0);
    try std.testing.expectEqual(@as(usize, 0), safe_inf.end_index);
}

test "Phase 1 hardening: dirty flags on tree mutations and scroll (P1-09)" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const root = try tree.createNode(null, .{
        .id = "root",
        .kind = .panel,
        .scrollable = true,
        .style = .{ .width_spec = .{ .px = 100 }, .height_spec = .{ .px = 50 } },
    });
    try std.testing.expect(tree.dirty.layout);
    tree.layoutTree(200, 200);
    tree.clearDirtyFlags();
    try std.testing.expect(!tree.dirty.layout);
    try std.testing.expect(!tree.dirty.paint);

    const child = try tree.createNode(root, .{
        .id = "child",
        .kind = .label,
        .text = "hi",
        .style = .{ .width_spec = .{ .px = 80 }, .height_spec = .{ .px = 120 } },
    });
    try std.testing.expect(tree.dirty.layout);
    tree.layoutTree(200, 200);
    tree.clearDirtyFlags();

    try tree.setNodeText(child, "hello");
    try std.testing.expect(tree.dirty.layout);
    tree.layoutTree(200, 200);
    tree.clearDirtyFlags();

    try std.testing.expect(tree.handleScroll(10, 10, -1.0));
    try std.testing.expect(tree.dirty.paint);
    tree.clearDirtyFlags();

    tree.clearChildren(root);
    try std.testing.expect(tree.dirty.layout);
    tree.clearDirtyFlags();

    tree.removeSubtree(root);
    try std.testing.expect(tree.dirty.layout);
}

test "Phase 1 hardening: TransitionManager applies opacity and transform offsets (P1-10)" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const n = try tree.createNode(null, .{ .id = "n", .kind = .panel });
    const nid = tree.idOf(n).?;

    var tm = ui_core.transitions.TransitionManager.init(std.testing.allocator);
    defer tm.deinit();
    try tm.start(.{
        .node = nid,
        .duration_s = 1.0,
        .easing = .linear,
        .from_alpha = 0.0,
        .to_alpha = 1.0,
        .from_offset_x = 0.0,
        .to_offset_x = 20.0,
        .from_offset_y = 0.0,
        .to_offset_y = 10.0,
    });
    tm.step(&tree, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), tree.nodes.items[n].style.opacity, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), tree.nodes.items[n].style.transform.translate_x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), tree.nodes.items[n].style.transform.translate_y, 0.01);
}

test "Phase 1 hardening: navigateDirectional ignores hidden ancestor children (P1-13)" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const a = try tree.createNode(null, .{
        .id = "a",
        .kind = .button,
        .focusable = true,
        .style = .{ .position = .absolute, .left = 0, .top = 0, .width_spec = .{ .px = 40 }, .height_spec = .{ .px = 20 } },
    });
    const hidden_parent = try tree.createNode(null, .{
        .id = "hp",
        .kind = .panel,
        .style = .{ .visible = false, .position = .absolute, .left = 100, .top = 0, .width_spec = .{ .px = 40 }, .height_spec = .{ .px = 20 } },
    });
    _ = try tree.createNode(hidden_parent, .{
        .id = "hb",
        .kind = .button,
        .focusable = true,
        .style = .{ .width_spec = .{ .px = 40 }, .height_spec = .{ .px = 20 } },
    });
    tree.layoutTree(400, 200);
    try std.testing.expectEqual(@as(?usize, null), ui_core.focus.navigateDirectional(&tree, a, .right));
}

test "Phase 1 hardening: UTF-8 mask/ellipsis and NineSlice clamping (P1-19, P1-20)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    // "éé" is 4 bytes, 2 codepoints
    _ = try tree.createNode(null, .{
        .id = "m",
        .kind = .label,
        .text = "éé",
        .mask_char = '*',
        .style = .{ .width_spec = .{ .px = 100 }, .height_spec = .{ .px = 20 } },
    });
    // UTF-8 ellipsis
    _ = try tree.createNode(null, .{
        .id = "e",
        .kind = .label,
        .text = "héllo wörld",
        .style = .{ .width_spec = .{ .px = 36 }, .height_spec = .{ .px = 20 }, .text_overflow = .ellipsis },
    });
    // NineSlice with rect smaller than left+right
    _ = try tree.createNode(null, .{
        .id = "ns",
        .kind = .panel,
        .style = .{
            .width_spec = .{ .px = 10 },
            .height_spec = .{ .px = 10 },
            .nine_slice = .{ .left = 8, .right = 8, .top = 8, .bottom = 8, .tex_w = 32, .tex_h = 32 },
            .texture_region = .{ .texture_id = 1, .u0 = 0, .v0 = 0, .u1 = 1, .v1 = 1 },
        },
    });
    tree.layoutTree(200, 200);
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    try tree.paint(alloc, &cmds);

    var saw_mask = false;
    var saw_ell = false;
    for (cmds.items) |cmd| {
        if (cmd == .text) {
            if (std.mem.eql(u8, cmd.text.content, "**")) saw_mask = true;
            if (std.mem.endsWith(u8, cmd.text.content, "...")) {
                try std.testing.expect(std.unicode.utf8ValidateSlice(cmd.text.content));
                saw_ell = true;
            }
        }
    }
    try std.testing.expect(saw_mask);
    try std.testing.expect(saw_ell);
}

test "Phase 1 hardening: UiRouter push/replace transactionality (P1-21)" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const s1 = try tree.createNode(null, .{ .id = "s1", .kind = .panel });
    const s1_id = tree.idOf(s1).?;

    var router = ui_core.router.UiRouter.init(std.testing.allocator);
    defer router.deinit();
    try router.push(&tree, s1_id);
    try std.testing.expect(tree.nodes.items[s1].style.visible);

    // Invalid screen ID must fail without hiding s1
    const bad_id: ui_core.UiNodeId = .{ .index = 9999, .generation = 1 };
    try std.testing.expectError(error.InvalidNode, router.push(&tree, bad_id));
    try std.testing.expect(tree.nodes.items[s1].style.visible);
    try std.testing.expectError(error.InvalidNode, router.replace(&tree, bad_id));
    try std.testing.expect(tree.nodes.items[s1].style.visible);
}

test "P1-12: PointerEvents and zero-opacity hitTestNode behavior" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const none_panel = try tree.createNode(null, .{
        .id = "none_panel",
        .kind = .panel,
        .pickable = true,
        .style = .{ .position = .absolute, .left = 0, .top = 0, .width_spec = .{ .px = 100 }, .height_spec = .{ .px = 100 }, .pointer_events = .none },
    });
    _ = try tree.createNode(none_panel, .{
        .id = "none_child",
        .kind = .button,
        .pickable = true,
        .style = .{ .width_spec = .{ .px = 50 }, .height_spec = .{ .px = 50 } },
    });

    const zero_op = try tree.createNode(null, .{
        .id = "zero_op",
        .kind = .button,
        .pickable = true,
        .style = .{ .position = .absolute, .left = 120, .top = 0, .width_spec = .{ .px = 100 }, .height_spec = .{ .px = 100 }, .opacity = 0.0 },
    });
    _ = zero_op;

    const children_only = try tree.createNode(null, .{
        .id = "children_only",
        .kind = .panel,
        .pickable = true,
        .style = .{ .position = .absolute, .left = 240, .top = 0, .width_spec = .{ .px = 100 }, .height_spec = .{ .px = 100 }, .pointer_events = .children_only },
    });
    const co_child = try tree.createNode(children_only, .{
        .id = "co_child",
        .kind = .button,
        .pickable = true,
        .style = .{ .width_spec = .{ .px = 40 }, .height_spec = .{ .px = 40 } },
    });

    const block_panel = try tree.createNode(null, .{
        .id = "block_panel",
        .kind = .panel,
        .pickable = false,
        .style = .{ .position = .absolute, .left = 360, .top = 0, .width_spec = .{ .px = 100 }, .height_spec = .{ .px = 100 }, .pointer_events = .block },
    });

    tree.layoutTree(800, 600);

    try std.testing.expectEqual(@as(?usize, null), tree.hitTest(20, 20));
    try std.testing.expectEqual(@as(?usize, null), tree.hitTest(150, 50));
    try std.testing.expectEqual(@as(?usize, co_child), tree.hitTest(250, 15));
    try std.testing.expectEqual(@as(?usize, null), tree.hitTest(320, 80));
    try std.testing.expectEqual(@as(?usize, block_panel), tree.hitTest(400, 50));
}

test "P1-11: paintNode propagates accumulated parent 2D transform to children" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const parent = try tree.createNode(null, .{
        .id = "parent",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .padding = 0,
            .width_spec = .{ .px = 100 },
            .height_spec = .{ .px = 100 },
            .transform = .{ .translate_x = 40, .translate_y = 20, .scale_x = 1.0, .scale_y = 1.0 },
        },
    });
    _ = try tree.createNode(parent, .{
        .id = "child",
        .kind = .panel,
        .style = .{
            .width_spec = .{ .px = 20 },
            .height_spec = .{ .px = 20 },
            .min_height = 20,
            .transform = .{ .translate_x = 5, .translate_y = 10, .scale_x = 1.0, .scale_y = 1.0 },
        },
    });

    tree.layoutTree(400, 300);

    var cmds: std.ArrayList(@import("graphics").DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);

    // Second rect command corresponds to child: parent (40,20) + child (5,10) = (45,30)
    try std.testing.expect(cmds.items.len >= 2);
    const child_rect = cmds.items[1].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 45.0), child_rect.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 30.0), child_rect.y, 0.01);
}

test "P1-18: rich_text emits DrawCommand.icon for icon spans" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    _ = try tree.createNode(null, .{
        .id = "rt",
        .kind = .label,
        .rich_text = true,
        .text = "[icon=settings] Settings [icon=check]",
        .style = .{ .position = .absolute, .left = 0, .top = 0, .width_spec = .{ .px = 240 }, .height_spec = .{ .px = 40 } },
    });

    tree.layoutTree(400, 300);

    var cmds: std.ArrayList(@import("graphics").DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);

    var icon_count: usize = 0;
    var saw_settings = false;
    var saw_check = false;
    for (cmds.items) |cmd| {
        if (cmd == .icon) {
            icon_count += 1;
            if (cmd.icon.kind == .settings) saw_settings = true;
            if (cmd.icon.kind == .check) saw_check = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), icon_count);
    try std.testing.expect(saw_settings);
    try std.testing.expect(saw_check);
}

test "P0-04: inputConsumed reflects pointer_capture_node, modal, and textbox focus" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const btn = try tree.createNode(null, .{
        .id = "btn",
        .kind = .button,
        .pickable = true,
        .focusable = true,
        .style = .{ .position = .absolute, .left = 0, .top = 0, .width_spec = .{ .px = 100 }, .height_spec = .{ .px = 40 } },
    });
    const tb = try tree.createNode(null, .{
        .id = "tb",
        .kind = .textbox,
        .focusable = true,
        .style = .{ .position = .absolute, .left = 0, .top = 50, .width_spec = .{ .px = 100 }, .height_spec = .{ .px = 40 } },
    });

    tree.layoutTree(400, 300);

    try std.testing.expect(!ui_core.focus.inputConsumed(&tree));

    // Pointer capture active
    _ = tree.updatePointer(10, 10, true, true, false);
    try std.testing.expectEqual(@as(?usize, btn), tree.pointer_capture_node);
    try std.testing.expect(ui_core.focus.inputConsumed(&tree));

    // Release pointer capture
    _ = tree.updatePointer(10, 10, false, false, true);
    try std.testing.expect(!ui_core.focus.inputConsumed(&tree));

    // Textbox focused
    tree.setFocus(tb, false);
    try std.testing.expect(ui_core.focus.inputConsumed(&tree));
}

test "BehaviorHost attaches, measures, updates, and detaches custom KnobState without modifying closed enums" {
    const KnobState = struct {
        value: f32,
        radius: f32,
        unmount_count: *usize,

        pub fn init(initial_value: f32, radius: f32, unmount_count: *usize) @This() {
            return .{ .value = initial_value, .radius = radius, .unmount_count = unmount_count };
        }
    };

    const knob_desc = ui_core.behavior.BehaviorDescriptor(KnobState){
        .measure = struct {
            fn call(
                state: *KnobState,
                _: *const ui_core.UiTree,
                _: ui_core.UiNodeId,
                avail_w: f32,
                avail_h: f32,
            ) ui_core.behavior.MeasureResult {
                const d = state.radius * 2.0;
                return .{
                    .width = @min(d, avail_w),
                    .height = @min(d, avail_h),
                };
            }
        }.call,
        .update = struct {
            fn call(state: *KnobState, _: *ui_core.UiTree, _: ui_core.UiNodeId, dt: f32) void {
                state.value = @min(1.0, state.value + dt * 0.5);
            }
        }.call,
        .unmount = struct {
            fn call(state: *KnobState, _: std.mem.Allocator) void {
                state.unmount_count.* += 1;
            }
        }.call,
    };

    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const knob_idx = try tree.createNode(null, .{
        .id = "volume_knob",
        .kind = .custom,
    });
    const knob_id = tree.idOf(knob_idx).?;

    var host = ui_core.behavior.BehaviorHost.init(std.testing.allocator);
    defer host.deinit();

    var unmount_count: usize = 0;
    const attached = try host.attach(KnobState, knob_id, knob_desc, .{ @as(f32, 0.25), @as(f32, 24.0), &unmount_count });
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), attached.value, 1e-6);

    const measured = host.measureNode(&tree, knob_id, 100.0, 100.0).?;
    try std.testing.expectApproxEqAbs(@as(f32, 48.0), measured.width, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 48.0), measured.height, 1e-6);

    host.updateAll(&tree, 0.5);
    const state_after = host.getState(KnobState, knob_id).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), state_after.value, 1e-6);

    try std.testing.expect(host.detach(knob_id));
    try std.testing.expectEqual(@as(usize, 1), unmount_count);
    try std.testing.expect(host.getState(KnobState, knob_id) == null);
    try std.testing.expect(!host.detach(knob_id));
    try std.testing.expectEqual(@as(usize, 1), unmount_count);
}

test "EventRouter dispatches in capture -> target -> bubble order and respects stopPropagation" {
    const er = ui_core.event_router;

    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel });
    const parent = try tree.createNode(root, .{ .id = "parent", .kind = .panel });
    const child = try tree.createNode(parent, .{ .id = "child", .kind = .button });

    const root_id = ui_core.UiNodeId{ .index = @intCast(root), .generation = tree.nodes.items[root].generation };
    const parent_id = ui_core.UiNodeId{ .index = @intCast(parent), .generation = tree.nodes.items[parent].generation };
    const child_id = ui_core.UiNodeId{ .index = @intCast(child), .generation = tree.nodes.items[child].generation };

    const Trace = struct {
        entries: [8]u8 = undefined,
        len: usize = 0,
        stop_at: ?u8 = null,

        fn record(self: *@This(), code: u8, ev: *er.UiEvent) void {
            self.entries[self.len] = code;
            self.len += 1;
            if (self.stop_at) |s| {
                if (s == code) ev.stopPropagation();
            }
        }
    };

    const Callbacks = struct {
        fn onRootCap(ctx: ?*anyopaque, ev: *er.UiEvent) void {
            const t: *Trace = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(ev.phase == .capture);
            t.record('R', ev);
        }
        fn onParentCap(ctx: ?*anyopaque, ev: *er.UiEvent) void {
            const t: *Trace = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(ev.phase == .capture);
            t.record('P', ev);
        }
        fn onChildTarget(ctx: ?*anyopaque, ev: *er.UiEvent) void {
            const t: *Trace = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(ev.phase == .target);
            t.record('C', ev);
        }
        fn onParentBubble(ctx: ?*anyopaque, ev: *er.UiEvent) void {
            const t: *Trace = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(ev.phase == .bubble);
            t.record('p', ev);
        }
        fn onRootBubble(ctx: ?*anyopaque, ev: *er.UiEvent) void {
            const t: *Trace = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(ev.phase == .bubble);
            t.record('r', ev);
        }
    };

    var router = er.EventRouter.init(std.testing.allocator);
    defer router.deinit();

    var trace = Trace{};
    try router.on(root_id, .click, true, Callbacks.onRootCap, &trace);
    try router.on(parent_id, .click, true, Callbacks.onParentCap, &trace);
    try router.on(child_id, .click, false, Callbacks.onChildTarget, &trace);
    try router.on(parent_id, .click, false, Callbacks.onParentBubble, &trace);
    try router.on(root_id, .click, false, Callbacks.onRootBubble, &trace);

    var ev = er.UiEvent{
        .kind = .click,
        .target = child_id,
        .current_target = child_id,
    };
    try router.dispatch(&tree, child, &ev);
    try std.testing.expectEqualStrings("RPCpr", trace.entries[0..trace.len]);

    // stopPropagation during capture halts before target and bubble.
    trace = .{ .stop_at = 'P' };
    ev = .{
        .kind = .click,
        .target = child_id,
        .current_target = child_id,
    };
    try router.dispatch(&tree, child, &ev);
    try std.testing.expectEqualStrings("RP", trace.entries[0..trace.len]);
    try std.testing.expect(ev.stop_propagation);

    // offNode removes listeners for that node.
    router.offNode(parent_id);
    trace = .{};
    ev = .{
        .kind = .click,
        .target = child_id,
        .current_target = child_id,
    };
    try router.dispatch(&tree, child, &ev);
    try std.testing.expectEqualStrings("RCr", trace.entries[0..trace.len]);
}

test "reparent moves nodes, updates roots/children, and rejects cycles" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const root_a = try tree.createNode(null, .{ .id = "root_a", .kind = .panel });
    const root_b = try tree.createNode(null, .{ .id = "root_b", .kind = .panel });
    const child = try tree.createNode(root_a, .{ .id = "child", .kind = .panel });
    const grandchild = try tree.createNode(child, .{ .id = "grandchild", .kind = .label, .text = "hi" });

    // Cycle rejection: reparenting a node under itself or its descendant must fail.
    try std.testing.expectError(error.CyclicHierarchy, tree.reparent(root_a, root_a));
    try std.testing.expectError(error.CyclicHierarchy, tree.reparent(root_a, child));
    try std.testing.expectError(error.CyclicHierarchy, tree.reparent(root_a, grandchild));

    // Move `child` from `root_a` to `root_b`.
    tree.clearDirtyFlags();
    try tree.reparent(child, root_b);
    try std.testing.expect(tree.dirty.layout);
    try std.testing.expectEqual(@as(?usize, root_b), tree.nodes.items[child].parent);
    try std.testing.expectEqual(@as(usize, 0), tree.nodes.items[root_a].children.items.len);
    try std.testing.expectEqual(@as(usize, 1), tree.nodes.items[root_b].children.items.len);
    try std.testing.expectEqual(child, tree.nodes.items[root_b].children.items[0]);

    // Move `child` to root (`null`).
    try tree.reparent(child, null);
    try std.testing.expectEqual(@as(?usize, null), tree.nodes.items[child].parent);
    try std.testing.expectEqual(@as(usize, 0), tree.nodes.items[root_b].children.items.len);
    try std.testing.expectEqual(@as(usize, 3), tree.roots.items.len);
}

test "flex_wrap wraps row children onto multiple lines" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const container = try tree.createNode(null, .{
        .id = "wrap_box",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .flex_wrap = .wrap,
            .width = 100,
            .height = 120,
            .padding = 0,
            .gap = 10,
        },
    });
    const c1 = try tree.createNode(container, .{
        .id = "c1",
        .kind = .panel,
        .style = .{ .width = 45, .height = 20, .min_height = 20 },
    });
    const c2 = try tree.createNode(container, .{
        .id = "c2",
        .kind = .panel,
        .style = .{ .width = 45, .height = 20, .min_height = 20 },
    });
    const c3 = try tree.createNode(container, .{
        .id = "c3",
        .kind = .panel,
        .style = .{ .width = 45, .height = 20, .min_height = 20 },
    });

    tree.layoutTree(400, 400);

    // c1 (0..45) + gap(10) + c2 (55..100) fit on line 0; c3 wraps to line 1 (x=0, y=30).
    try std.testing.expectApproxEqAbs(@as(f32, 0), tree.nodes.items[c1].layout.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0), tree.nodes.items[c1].layout.y, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 55), tree.nodes.items[c2].layout.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0), tree.nodes.items[c2].layout.y, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0), tree.nodes.items[c3].layout.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 30), tree.nodes.items[c3].layout.y, 0.1);
}

test "align_self overrides container align_items per child" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const container = try tree.createNode(null, .{
        .id = "col",
        .kind = .panel,
        .style = .{
            .direction = .column,
            .align_items = .start,
            .width = 200,
            .height = 200,
            .padding = 0,
            .gap = 0,
        },
    });
    const c_start = try tree.createNode(container, .{
        .id = "c_start",
        .kind = .panel,
        .style = .{ .width = 40, .height = 20, .min_height = 20 },
    });
    const c_center = try tree.createNode(container, .{
        .id = "c_center",
        .kind = .panel,
        .style = .{ .width = 40, .height = 20, .min_height = 20, .align_self = .center },
    });
    const c_end = try tree.createNode(container, .{
        .id = "c_end",
        .kind = .panel,
        .style = .{ .width = 40, .height = 20, .min_height = 20, .align_self = .end },
    });

    tree.layoutTree(400, 400);

    try std.testing.expectApproxEqAbs(@as(f32, 0), tree.nodes.items[c_start].layout.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 80), tree.nodes.items[c_center].layout.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 160), tree.nodes.items[c_end].layout.x, 0.1);
}

test "grid row_span reserves cells in subsequent rows" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const grid = try tree.createNode(null, .{
        .id = "grid",
        .kind = .panel,
        .style = .{
            .layout_mode = .grid,
            .grid = .{
                .columns = 2,
                .column_gap = 10,
                .row_gap = 10,
                .cell_width = 50,
                .cell_height = 30,
            },
            .width = 110,
            .height = 100,
            .padding = 0,
        },
    });

    // Item A at (col 0, row 0) spanning 2 rows.
    const a = try tree.createNode(grid, .{
        .id = "a",
        .kind = .panel,
        .style = .{ .row_span = 2, .height = 70, .min_height = 30 },
    });
    // Item B goes to (col 1, row 0).
    const b = try tree.createNode(grid, .{
        .id = "b",
        .kind = .panel,
        .style = .{ .height = 30, .min_height = 30 },
    });
    // Item C must skip (col 0, row 1) because A spans into it, and land at (col 1, row 1).
    const c = try tree.createNode(grid, .{
        .id = "c",
        .kind = .panel,
        .style = .{ .height = 30, .min_height = 30 },
    });

    tree.layoutTree(400, 400);

    try std.testing.expectApproxEqAbs(@as(f32, 0), tree.nodes.items[a].layout.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0), tree.nodes.items[a].layout.y, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 60), tree.nodes.items[b].layout.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0), tree.nodes.items[b].layout.y, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 60), tree.nodes.items[c].layout.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 40), tree.nodes.items[c].layout.y, 0.1);
}

test "MaterialRegistry generational handles and updateParams last-good fallback" {
    var reg = ui_core.material.MaterialRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const h1 = try reg.create(.{
        .name = "hud_glow",
        .blend = .additive,
        .params = .{ 1.0, 2.0, 3.0, 4.0 },
    });
    try std.testing.expect(reg.resolve(h1) != null);
    try std.testing.expectEqual(ui_core.material.UiBlendMode.additive, reg.resolve(h1).?.blend);

    // Valid update succeeds.
    try std.testing.expect(reg.updateParams(h1, .{ 5.0, 6.0, 7.0, 8.0 }, true));
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), reg.resolve(h1).?.params[0], 1e-6);

    // Invalid update preserves last-good params.
    try std.testing.expect(!reg.updateParams(h1, .{ 99.0, 99.0, 99.0, 99.0 }, false));
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), reg.resolve(h1).?.params[0], 1e-6);

    // Destroy invalidates h1; recreating reuses slot with bumped generation.
    try std.testing.expect(reg.destroy(h1));
    try std.testing.expect(reg.resolve(h1) == null);
    try std.testing.expect(!reg.updateParams(h1, .{ 1.0, 1.0, 1.0, 1.0 }, true));

    const h2 = try reg.create(.{ .name = "reused" });
    try std.testing.expectEqual(h1.index, h2.index);
    try std.testing.expect(h2.generation != h1.generation);
    try std.testing.expect(reg.resolve(h1) == null);
    try std.testing.expect(reg.resolve(h2) != null);
}

test "MaterialRegistry owns name and wgsl_source and supports get, setParams, and setWgsl" {
    var reg = ui_core.material.MaterialRegistry.init(std.testing.allocator);
    defer reg.deinit();

    var name_buf = [_]u8{ 'd', 'y', 'n', '_', 'm', 'a', 't' };
    var wgsl_buf = [_]u8{ '/', '/', ' ', 'v', '1' };
    const handle = try reg.create(.{
        .name = &name_buf,
        .wgsl_source = &wgsl_buf,
        .texture_id = 77,
    });
    // Mutate caller buffers to verify registry owns independent copies.
    name_buf[0] = 'X';
    wgsl_buf[4] = '9';

    const d0 = reg.get(handle).?;
    try std.testing.expectEqualStrings("dyn_mat", d0.name);
    try std.testing.expectEqualStrings("// v1", d0.wgsl_source.?);
    try std.testing.expectEqual(@as(u64, 77), d0.texture_id);
    try std.testing.expectEqual(@as(u64, 1), d0.revision);

    try std.testing.expect(reg.setParams(handle, .{ 0.25, 0.5, 0.75, 1.0 }));
    const d1 = reg.get(handle).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), d1.params[0], 1e-6);
    try std.testing.expectEqual(@as(u64, 2), d1.revision);

    try std.testing.expect(try reg.setWgsl(handle, "// v2"));
    const d2 = reg.get(handle).?;
    try std.testing.expectEqualStrings("// v2", d2.wgsl_source.?);
    try std.testing.expectEqual(@as(u64, 3), d2.revision);
}

test "computeImageFitRect handles stretch, contain, cover, and center" {
    const box = ui_core.Rect{ .x = 10, .y = 20, .width = 200, .height = 100 };

    const stretch = ui_core.material.computeImageFitRect(box, 100, 100, .stretch);
    try std.testing.expectApproxEqAbs(@as(f32, 10), stretch.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 200), stretch.width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 100), stretch.height, 1e-4);

    // 100x100 in 200x100 -> contain fits 100x100 centered at x=60, y=20.
    const contain = ui_core.material.computeImageFitRect(box, 100, 100, .contain);
    try std.testing.expectApproxEqAbs(@as(f32, 60), contain.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20), contain.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 100), contain.width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 100), contain.height, 1e-4);

    // 100x100 in 200x100 -> cover scales to 200x200 centered at x=10, y=-30.
    const cover = ui_core.material.computeImageFitRect(box, 100, 100, .cover);
    try std.testing.expectApproxEqAbs(@as(f32, 10), cover.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -30), cover.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 200), cover.width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 200), cover.height, 1e-4);

    // 40x20 in 200x100 -> center at x=90, y=60.
    const center = ui_core.material.computeImageFitRect(box, 40, 20, .center);
    try std.testing.expectApproxEqAbs(@as(f32, 90), center.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 60), center.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 40), center.width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20), center.height, 1e-4);
}

test "UiTheme.resolveStyle applies state precedence and focus ring" {
    const t = ui_core.theme.UiTheme.dark();
    const base = ui_core.UiStyle{};

    const hovered = t.resolveStyle(base, .{ .hovered = true });
    try std.testing.expectApproxEqAbs(t.accent_hover.r, hovered.bg_color.r, 1e-5);

    const pressed = t.resolveStyle(base, .{ .hovered = true, .pressed = true });
    try std.testing.expectApproxEqAbs(t.accent.r, pressed.bg_color.r, 1e-5);

    const focused = t.resolveStyle(base, .{ .focused = true });
    try std.testing.expectApproxEqAbs(base.focus_ring_color.r, focused.border_color.r, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), focused.border_widths[0], 1e-5);

    const disabled = t.resolveStyle(base, .{ .hovered = true, .pressed = true, .disabled = true });
    try std.testing.expectApproxEqAbs(t.bg_inset.r, disabled.bg_color.r, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), disabled.opacity, 1e-5);
}

test "TransitionManager delay_s, scale, ping_pong repeat, and game_time clock" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const box = try tree.createNode(null, .{
        .id = "box",
        .kind = .panel,
        .style = .{ .width_spec = .{ .px = 50 }, .height_spec = .{ .px = 50 } },
    });
    const box_id = tree.idOf(box).?;

    var mgr = ui_core.transitions.TransitionManager.init(std.testing.allocator);
    defer mgr.deinit();

    try mgr.start(.{
        .node = box_id,
        .duration_s = 1.0,
        .delay_s = 0.5,
        .repeat_count = 1,
        .ping_pong = true,
        .clock = .game_time,
        .easing = .linear,
        .from_scale = 1.0,
        .to_scale = 2.0,
    });

    // Realtime dt should not advance a game_time transition.
    mgr.stepWithClocks(&tree, 1.0, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), tree.nodes.items[box].style.transform.scale_x, 1e-4);

    // First 0.5s game_time consumes delay_s without advancing progress.
    mgr.stepWithClocks(&tree, 0.0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), tree.nodes.items[box].style.transform.scale_x, 1e-4);

    // Advance 0.5s into forward cycle -> scale 1.5.
    mgr.stepWithClocks(&tree, 0.0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), tree.nodes.items[box].style.transform.scale_x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), tree.nodes.items[box].style.transform.scale_y, 1e-4);

    // Advance 1.0s: finishes forward cycle, enters ping_pong reverse cycle at 0.5s -> scale 1.5.
    mgr.stepWithClocks(&tree, 0.0, 1.0);
    try std.testing.expectEqual(@as(usize, 1), mgr.items.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), tree.nodes.items[box].style.transform.scale_x, 1e-4);

    // Finish reverse cycle -> scale returns to 1.0 and transition is removed.
    mgr.stepWithClocks(&tree, 0.0, 0.5);
    try std.testing.expectEqual(@as(usize, 0), mgr.items.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), tree.nodes.items[box].style.transform.scale_x, 1e-4);
}

test "FontRegistry register, resolve, and scaleFor" {
    var reg = ui_core.fonts.FontRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const handle = try reg.register(.{
        .name = "Inter",
        .base_px = 16.0,
        .line_height = 1.4,
    });

    const desc = reg.resolve(handle).?;
    try std.testing.expectEqualStrings("Inter", desc.name);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), desc.base_px, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.4), desc.line_height, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), reg.scaleFor(handle, 32.0), 1e-6);

    const stale: ui_core.fonts.FontHandle = .{ .index = handle.index, .generation = 99 };
    try std.testing.expect(reg.resolve(stale) == null);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), reg.scaleFor(stale, 24.0), 1e-6);
}

test "FontRegistry assigns monotonic font_id and optionally owns TTF bytes" {
    var reg = ui_core.fonts.FontRegistry.init(std.testing.allocator);
    defer reg.deinit();

    var raw = [_]u8{ 0x00, 0x01, 0x00, 0x00 };
    const h1 = try reg.register(.{
        .name = "CustomA",
        .ttf_bytes = &raw,
        .copy_ttf_bytes = true,
    });
    raw[0] = 0xFF;

    const h2 = try reg.register(.{
        .name = "CustomB",
    });

    const id1 = reg.fontIdFor(h1);
    const id2 = reg.fontIdFor(h2);
    try std.testing.expect(id1 >= 1);
    try std.testing.expect(id2 > id1);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x01, 0x00, 0x00 }, reg.ttfBytesFor(id1).?);
    try std.testing.expect(reg.ttfBytesFor(id2) == null);
}

test "UiCanvas save/restore, transforms, drawArc, and drawBezierQuadratic" {
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);

    var cv = ui_core.canvas.UiCanvas.init(std.testing.allocator, &cmds);

    // Underflow on empty stack
    try std.testing.expectError(error.StateStackUnderflow, cv.restore());

    try cv.save();
    cv.translate(10.0, 20.0);
    cv.scale(2.0, 3.0);
    cv.setOpacity(0.5);
    try cv.pushClip(5.0, 5.0, 50.0, 40.0);
    try cv.fillRect(1.0, 2.0, 10.0, 10.0, .{ .r = 1.0, .g = 0.0, .b = 0.0, .a = 1.0 });
    try cv.restore();

    // State should be restored and clip_pop automatically emitted
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cv.state.matrix[4], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cv.state.matrix[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cv.state.opacity, 1e-6);
    try std.testing.expectEqual(@as(usize, 0), cv.state.clip_depth);

    // Verify transformed rect coordinates: x = 10 + 1*2 = 12, y = 20 + 2*3 = 26, w = 20, h = 30
    try std.testing.expectEqual(@as(usize, 3), cmds.items.len);
    try std.testing.expect(cmds.items[0] == .clip_push);
    try std.testing.expect(cmds.items[1] == .rect);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0), cmds.items[1].rect.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 26.0), cmds.items[1].rect.y, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), cmds.items[1].rect.width, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 30.0), cmds.items[1].rect.height, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), cmds.items[1].rect.color.a, 1e-5);
    try std.testing.expect(cmds.items[2] == .clip_pop);

    // drawArc and drawBezierQuadratic emit rect segments
    const before_arc = cmds.items.len;
    try cv.drawArc(100.0, 100.0, 20.0, 0.0, std.math.pi * 0.5, 8, 2.0, .{ .r = 0.0, .g = 1.0, .b = 0.0, .a = 1.0 });
    try std.testing.expect(cmds.items.len > before_arc);

    const before_bezier = cmds.items.len;
    try cv.drawBezierQuadratic(0.0, 0.0, 50.0, 100.0, 100.0, 0.0, 8, 2.0, .{ .r = 0.0, .g = 0.0, .b = 1.0, .a = 1.0 });
    try std.testing.expect(cmds.items.len > before_bezier);
}

test "BindingStore: subscribe, setAndNotify, notifyAll, and unsubscribeNode" {
    var store = ui_core.binding.BindingStore.init(std.testing.allocator);
    defer store.deinit();

    const CounterCtx = struct {
        calls: usize = 0,
        last_int: i64 = 0,
        fn onChanged(ctx: ?*anyopaque, _: []const u8, value: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (value == .int_) self.last_int = value.int_;
        }
    };

    var ctx_a = CounterCtx{};
    var ctx_b = CounterCtx{};
    const node_a: ui_core.UiNodeId = @bitCast(@as(u64, 1));
    const node_b: ui_core.UiNodeId = @bitCast(@as(u64, 2));
    try store.subscribe("hp", node_a, CounterCtx.onChanged, &ctx_a);
    try store.subscribe("hp", node_b, CounterCtx.onChanged, &ctx_b);

    try store.setAndNotify("hp", .{ .int_ = 42 });
    try std.testing.expectEqual(@as(usize, 1), ctx_a.calls);
    try std.testing.expectEqual(@as(i64, 42), ctx_a.last_int);
    try std.testing.expectEqual(@as(usize, 1), ctx_b.calls);
    try std.testing.expectEqual(@as(i64, 42), ctx_b.last_int);

    // Unchanged value should not notify
    try store.setAndNotify("hp", .{ .int_ = 42 });
    try std.testing.expectEqual(@as(usize, 1), ctx_a.calls);

    // Unsubscribe node 1, then notifyAll
    store.unsubscribeNode(node_a);
    store.notifyAll();
    try std.testing.expectEqual(@as(usize, 1), ctx_a.calls);
    try std.testing.expectEqual(@as(usize, 2), ctx_b.calls);
}

test "VirtualGridWindow: ensureVisible scrolls up, down, or stays put" {
    const ensureVisible = ui_core.binding.VirtualGridWindow.ensureVisible;
    // 2 columns, row_height = 20, viewport_height = 100, current_scroll_y = 40 (visible rows 2..6, items 4..13)
    // Item 6 is on row 3 (y=60..80), already visible -> unchanged
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), ensureVisible(6, 2, 20.0, 40.0, 100.0), 1e-5);
    // Item 2 is on row 1 (y=20..40), above scroll_y=40 -> scrolls up to 20
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), ensureVisible(2, 2, 20.0, 40.0, 100.0), 1e-5);
    // Item 15 is on row 7 (y=140..160), below 40+100=140 -> scrolls down to 60
    try std.testing.expectApproxEqAbs(@as(f32, 60.0), ensureVisible(15, 2, 20.0, 40.0, 100.0), 1e-5);
}

test "DragDropState: drag_threshold_px and threshold_met tracking" {
    var dd = ui_core.drag_drop.DragDropState{};
    dd.beginDrag(@bitCast(@as(u64, 10)), .{ .item_id = 99 }, 100.0, 200.0);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), dd.start_x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 200.0), dd.start_y, 1e-5);
    try std.testing.expect(!dd.threshold_met);

    // Move less than 4.0px
    dd.updateDrag(102.0, 201.0, null);
    try std.testing.expect(!dd.threshold_met);

    // Move >= 4.0px
    dd.updateDrag(104.0, 200.0, null);
    try std.testing.expect(dd.threshold_met);

    dd.cancelDrag();
    try std.testing.expect(!dd.threshold_met);
}

test "UiRuntime init, step, and paint" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const panel = try rt.tree.createNode(null, .{
        .id = "rt_panel",
        .kind = .panel,
        .style = .{
            .width_spec = .{ .px = 160 },
            .height_spec = .{ .px = 80 },
            .min_height = 80,
            .bg_color = .{ .r = 0.2, .g = 0.3, .b = 0.4, .a = 1.0 },
        },
    });

    rt.step(0.016, 0.016, 800, 600, 1.0);
    try std.testing.expect(!rt.tree.dirty.layout);
    try std.testing.expectApproxEqAbs(@as(f32, 160.0), rt.tree.nodes.items[panel].layout.width, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 80.0), rt.tree.nodes.items[panel].layout.height, 0.5);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try rt.paint(std.testing.allocator, &cmds);
    try std.testing.expect(cmds.items.len > 0);
}

test "UiSurfaceRegistry lifecycle, resize, and mapPlanarUvToLocal" {
    var reg = ui_core.surface.UiSurfaceRegistry.init(std.testing.allocator);
    defer reg.deinit();

    const s0 = try reg.create(.screen, 1280.0, 720.0, 1.0);
    const s1 = try reg.create(.world_planar, 512.0, 256.0, 2.0);

    const resolved0 = reg.resolve(s0).?;
    try std.testing.expectEqual(ui_core.surface.UiSurfaceMode.screen, resolved0.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 1280.0), resolved0.width, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 720.0), resolved0.height, 1e-6);
    try std.testing.expect(resolved0.active);

    try std.testing.expect(reg.resize(s1, 1024.0, 512.0, 1.5));
    const resolved1 = reg.resolve(s1).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1024.0), resolved1.width, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 512.0), resolved1.height, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), resolved1.dpi_scale, 1e-6);

    reg.destroy(s0);
    try std.testing.expect(reg.resolve(s0) == null);
    try std.testing.expect(!reg.resize(s0, 100.0, 100.0, 1.0));

    // Reusing destroyed slot bumps generation so stale handle stays invalid.
    const s0_reused = try reg.create(.offscreen, 64.0, 64.0, 1.0);
    try std.testing.expectEqual(s0.index, s0_reused.index);
    try std.testing.expect(s0_reused.generation != s0.generation);
    try std.testing.expect(reg.resolve(s0) == null);
    try std.testing.expect(reg.resolve(s0_reused) != null);

    const pt_mid = ui_core.surface.mapPlanarUvToLocal(0.5, 0.25, 800.0, 400.0);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), pt_mid.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), pt_mid.y, 1e-6);

    const pt_clamped = ui_core.surface.mapPlanarUvToLocal(-0.5, 2.0, 800.0, 400.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), pt_clamped.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), pt_clamped.y, 1e-6);
}

test "buildSemanticSnapshot captures live nodes, roles, and states" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const root = try tree.createNode(null, .{ .id = "root_panel", .kind = .panel });
    const btn = try tree.createNode(root, .{ .id = "play_btn", .kind = .button, .text = "Play", .focusable = true });
    const chk = try tree.createNode(root, .{ .id = "mute_chk", .kind = .custom, .text = "Mute" });
    const dead = try tree.createNode(root, .{ .id = "dead_lbl", .kind = .label, .text = "Gone" });

    tree.nodes.items[btn].focused = true;
    tree.nodes.items[chk].checked = true;
    tree.nodes.items[chk].selected = true;
    tree.nodes.items[chk].disabled = true;
    tree.nodes.items[dead].alive = false;
    defer tree.nodes.items[dead].alive = true;

    var snapshot: std.ArrayList(ui_core.accessibility.SemanticNode) = .empty;
    defer snapshot.deinit(std.testing.allocator);

    try ui_core.accessibility.buildSemanticSnapshot(std.testing.allocator, &tree, &snapshot);
    try std.testing.expectEqual(@as(usize, 3), snapshot.items.len);

    try std.testing.expectEqual(ui_core.accessibility.SemanticRole.panel, snapshot.items[0].role);
    try std.testing.expectEqualStrings("root_panel", snapshot.items[0].label);

    try std.testing.expectEqual(ui_core.accessibility.SemanticRole.button, snapshot.items[1].role);
    try std.testing.expectEqualStrings("Play", snapshot.items[1].label);
    try std.testing.expect(snapshot.items[1].focused);
    try std.testing.expect(!snapshot.items[1].disabled);

    try std.testing.expectEqual(ui_core.accessibility.SemanticRole.custom, snapshot.items[2].role);
    try std.testing.expectEqualStrings("Mute", snapshot.items[2].label);
    try std.testing.expect(snapshot.items[2].checked);
    try std.testing.expect(snapshot.items[2].selected);
    try std.testing.expect(snapshot.items[2].disabled);
}

test "accessible name follows visible text unless an explicit name is set" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const label = try tree.createNode(null, .{ .id = "status", .kind = .label, .text = "Play" });
    var snapshot: std.ArrayList(ui_core.accessibility.SemanticNode) = .empty;
    defer snapshot.deinit(std.testing.allocator);
    try ui_core.accessibility.buildSemanticSnapshot(std.testing.allocator, &tree, &snapshot);
    try std.testing.expectEqualStrings("Play", snapshot.items[0].label);

    try tree.setText(label, "Jogar");
    snapshot.clearRetainingCapacity();
    try ui_core.accessibility.buildSemanticSnapshot(std.testing.allocator, &tree, &snapshot);
    try std.testing.expectEqualStrings("Jogar", snapshot.items[0].label);

    const named = try tree.createNode(null, .{ .id = "named", .kind = .button, .text = "Go", .accessible_name = "Start game" });
    _ = named;
    snapshot.clearRetainingCapacity();
    try ui_core.accessibility.buildSemanticSnapshot(std.testing.allocator, &tree, &snapshot);
    try std.testing.expectEqualStrings("Start game", snapshot.items[1].label);
}

test "assistive actions focus, activate, and set a textbox value" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const button = try tree.createNode(null, .{ .id = "go", .kind = .button, .text = "Go", .focusable = true });
    const box = try tree.createNode(null, .{ .id = "name", .kind = .textbox, .text = "A", .focusable = true });
    try ui_core.accessibility.applyAssistiveAction(&tree, tree.idOf(button).?, .activate, "");
    try std.testing.expectEqual(button, tree.focused_node.?);
    try ui_core.accessibility.applyAssistiveAction(&tree, tree.idOf(box).?, .set_value, "Bee");
    try std.testing.expectEqualStrings("Bee", tree.nodes.items[box].text);
    try std.testing.expectError(error.UnsupportedAction, ui_core.accessibility.applyAssistiveAction(&tree, tree.idOf(box).?, .activate, ""));
}

test "rich text link hit regions follow wrapped spans and ignore edge spaces" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const node = try tree.createNode(null, .{
        .id = "copy",
        .kind = .label,
        .rich_text = true,
        .text = "see [link=docs]read me[/link] now",
        .style = .{ .text_overflow = .wrap, .width = 40, .padding = 0 },
    });
    tree.layoutTree(200, 80);
    var found_link = false;
    var y: f32 = 0;
    while (y < 40) : (y += 2) {
        var x: f32 = 0;
        while (x < 40) : (x += 2) {
            if (tree.hitRichTextLink(node, x, y)) |id| {
                try std.testing.expectEqualStrings("docs", id);
                found_link = true;
            }
        }
    }
    try std.testing.expect(found_link);
    try std.testing.expect(tree.hitRichTextLink(node, 400, 4) == null);
    // The leading word is outside the link, so a hit on the first glyph column misses.
    try std.testing.expect(tree.hitRichTextLink(node, 1, 2) == null);

    var spans: std.ArrayList(ui_core.rich_text.RichTextSpan) = .empty;
    defer spans.deinit(std.testing.allocator);
    try ui_core.rich_text.parseRichText(std.testing.allocator, "[link=docs] read [/link]", &spans);
    try std.testing.expectEqualStrings("docs", spans.items[0].text.link.?);
}

test "Milestone D: core-only UiRuntime stress (1000 create/destroy + paint cycles, zero leaks)" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    var frame_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame_arena.deinit();

    for (0..1000) |i| {
        const panel = try rt.tree.createNode(null, .{
            .id = "stress_panel",
            .kind = .panel,
            .style = .{ .position = .absolute, .left = 10, .top = 10, .width_spec = .{ .px = 200 }, .height_spec = .{ .px = 80 } },
        });
        _ = try rt.tree.createNode(panel, .{
            .id = "stress_btn",
            .kind = .button,
            .text = "Action",
            .focusable = true,
        });
        try rt.bindings.setAndNotify("score", .{ .int_ = @intCast(i) });
        rt.step(1.0 / 60.0, 1.0 / 60.0, 1280, 720, 1.0);

        _ = frame_arena.reset(.retain_capacity);
        var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
        try rt.paint(frame_arena.allocator(), &cmds);
        try std.testing.expect(cmds.items.len >= 2);

        rt.tree.removeSubtree(panel);
    }
}

test "UiCanvas.drawLine diagonal endpoints, zero thickness, and curve tracing" {
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);

    var cv = ui_core.canvas.UiCanvas.init(std.testing.allocator, &cmds);

    // Zero or negative thickness emits nothing.
    try cv.drawLine(0.0, 0.0, 20.0, 20.0, 0.0, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
    try std.testing.expectEqual(@as(usize, 0), cmds.items.len);

    // Diagonal line covers both start (0,0) and end (10,10).
    try cv.drawLine(0.0, 0.0, 10.0, 10.0, 2.0, .{ .r = 1, .g = 0, .b = 0, .a = 1 });
    try std.testing.expect(cmds.items.len >= 2);
    const first = cmds.items[0].rect;
    const last = cmds.items[cmds.items.len - 1].rect;
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), first.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), first.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), last.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), last.y, 1e-4);
}

test "Grid layout tracks row_span beyond 64 columns and flex_wrap percent is not doubled" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    // 70-column grid: item at col 66 with row_span = 2 must block col 66 on row 1.
    const grid = try tree.createNode(null, .{
        .id = "wide_grid",
        .kind = .panel,
        .style = .{
            .width_spec = .{ .px = 700 },
            .height_spec = .{ .px = 100 },
            .padding = 0,
            .layout_mode = .grid,
            .grid = .{ .columns = 70, .column_gap = 0, .row_gap = 0, .cell_width = 10, .cell_height = 20 },
        },
    });
    _ = try tree.createNode(grid, .{
        .id = "span_head",
        .kind = .panel,
        .style = .{ .col_span = 66, .min_height = 20 },
    });
    const tall = try tree.createNode(grid, .{
        .id = "tall_66",
        .kind = .panel,
        .style = .{ .row_span = 2, .min_height = 40 },
    });
    _ = try tree.createNode(grid, .{
        .id = "tail_row0",
        .kind = .panel,
        .style = .{ .col_span = 3, .min_height = 20 },
    });
    const row1_fill = try tree.createNode(grid, .{
        .id = "row1_fill",
        .kind = .panel,
        .style = .{ .col_span = 66, .min_height = 20 },
    });
    const row1_after_tall = try tree.createNode(grid, .{
        .id = "row1_after_tall",
        .kind = .panel,
        .style = .{ .min_height = 20 },
    });

    // flex_wrap with 50% width child in a 200px container should yield 100px, not 50px.
    const wrap_box = try tree.createNode(null, .{
        .id = "wrap_box",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .flex_wrap = .wrap,
            .width_spec = .{ .px = 200 },
            .height_spec = .{ .px = 100 },
            .padding = 0,
            .gap = 0,
        },
    });
    const half = try tree.createNode(wrap_box, .{
        .id = "half",
        .kind = .panel,
        .style = .{ .width_spec = .{ .percent = 50 }, .min_height = 20 },
    });

    tree.layoutTree(800, 600);
    try std.testing.expectApproxEqAbs(@as(f32, 660.0), tree.nodes.items[tall].layout.x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tree.nodes.items[row1_fill].layout.x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), tree.nodes.items[row1_fill].layout.y, 0.5);
    // Col 66 is occupied by `tall_66`, so `row1_after_tall` must skip to col 67 (x = 670).
    try std.testing.expectApproxEqAbs(@as(f32, 670.0), tree.nodes.items[row1_after_tall].layout.x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), tree.nodes.items[half].layout.width, 0.5);
}

test "PaintExtra.image supports ImageFit and FontRegistry resolves font_size_px in UiTree" {
    var font_reg = ui_core.fonts.FontRegistry.init(std.testing.allocator);
    defer font_reg.deinit();
    const font_h = try font_reg.register(.{ .name = "UI", .base_px = 16.0 });

    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    tree.setFontRegistry(&font_reg);

    const img_node = try tree.createNode(null, .{
        .id = "img_contain",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .width_spec = .{ .px = 200 },
            .height_spec = .{ .px = 100 },
            .opacity = 0.5,
        },
        .paint_extra = .{
            .image = .{
                .texture_id = 42,
                .width = 100,
                .height = 100,
                .fit = .contain,
                .tint = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
            },
        },
    });
    _ = img_node;

    const lbl = try tree.createNode(null, .{
        .id = "scaled_lbl",
        .kind = .label,
        .text = "Hi",
        .style = .{
            .font_handle = font_h,
            .font_size_px = 48.0, // 48 / 16 = 3.0 scale
        },
    });

    tree.layoutTree(800, 600);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), tree.resolveFontScale(tree.nodes.items[lbl].style), 1e-5);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);

    var saw_fitted_image = false;
    var saw_scaled_text = false;
    for (cmds.items) |cmd| {
        switch (cmd) {
            .image => |im| {
                saw_fitted_image = true;
                try std.testing.expectApproxEqAbs(@as(f32, 50.0), im.x, 0.5);
                try std.testing.expectApproxEqAbs(@as(f32, 0.0), im.y, 0.5);
                try std.testing.expectApproxEqAbs(@as(f32, 100.0), im.width, 0.5);
                try std.testing.expectApproxEqAbs(@as(f32, 100.0), im.height, 0.5);
                try std.testing.expectApproxEqAbs(@as(f32, 0.5), im.tint.a, 1e-5);
            },
            .text => |tx| {
                if (std.mem.eql(u8, tx.content, "Hi")) {
                    saw_scaled_text = true;
                    try std.testing.expectApproxEqAbs(@as(f32, 3.0), tx.scale, 1e-5);
                }
            },
            else => {},
        }
    }
    try std.testing.expect(saw_fitted_image);
    try std.testing.expect(saw_scaled_text);
}

test "BehaviorHost.updateAll prunes destroyed nodes and UiTree clears modal state on removeSubtree" {
    const State = struct {
        unmounts: *usize,
        updates: *usize,
    };
    const desc = ui_core.behavior.BehaviorDescriptor(State){
        .update = struct {
            fn call(s: *State, _: *ui_core.UiTree, _: ui_core.UiNodeId, _: f32) void {
                s.updates.* += 1;
            }
        }.call,
        .unmount = struct {
            fn call(s: *State, _: std.mem.Allocator) void {
                s.unmounts.* += 1;
            }
        }.call,
    };

    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const modal = try tree.createNode(null, .{
        .id = "modal",
        .kind = .panel,
        .style = .{ .layer = .modal },
    });
    const m_btn = try tree.createNode(modal, .{ .id = "m_btn", .kind = .button, .focusable = true });
    tree.sanitizeFocus();
    try std.testing.expectEqual(@as(?usize, modal), tree.last_modal_root);

    var host = ui_core.behavior.BehaviorHost.init(std.testing.allocator);
    defer host.deinit();

    var unmounts: usize = 0;
    var updates: usize = 0;
    _ = try host.attach(State, tree.idOf(m_btn).?, desc, State{ .unmounts = &unmounts, .updates = &updates });

    host.updateAll(&tree, 0.016);
    try std.testing.expectEqual(@as(usize, 1), updates);
    try std.testing.expectEqual(@as(usize, 0), unmounts);

    tree.removeSubtree(modal);
    try std.testing.expectEqual(@as(?usize, null), tree.last_modal_root);

    // updateAll should prune the destroyed node's behavior and invoke unmount once.
    host.updateAll(&tree, 0.016);
    try std.testing.expectEqual(@as(usize, 1), updates);
    try std.testing.expectEqual(@as(usize, 1), unmounts);
}

test "UiSurfaceConfig, free_indices pre-reservation, and raycastWorldPlanar" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    var reg = ui_core.surface.UiSurfaceRegistry.init(std.testing.allocator);
    defer reg.deinit();

    // Stress create/destroy cycle to verify free_indices capacity is pre-reserved without silent failures.
    var ids: [32]ui_core.surface.UiSurfaceId = undefined;
    for (&ids) |*slot_id| {
        slot_id.* = try reg.create(.offscreen, 256.0, 256.0, 1.0);
    }
    for (ids) |slot_id| {
        reg.destroy(slot_id);
        try std.testing.expect(reg.resolve(slot_id) == null);
    }
    try std.testing.expectEqual(@as(usize, 32), reg.free_indices.items.len);

    const screen_surf = try reg.createWithConfig(.{
        .mode = .screen,
        .width = 1280.0,
        .height = 720.0,
        .tree = &tree,
        .render_target_texture_id = 42,
    });
    const screen_resolved = reg.resolve(screen_surf).?;
    try std.testing.expectEqual(@as(?*ui_core.UiTree, &tree), screen_resolved.tree);
    try std.testing.expectEqual(@as(u64, 42), screen_resolved.render_target_texture_id);
    // Non-world_planar surface returns null for world planar raycast.
    try std.testing.expect(reg.raycastWorldPlanar(screen_surf, .{ 0, 0, 5 }, .{ 0, 0, -1 }) == null);

    const world_surf = try reg.createWithConfig(.{
        .mode = .world_planar,
        .width = 800.0,
        .height = 400.0,
        .dpi_scale = 1.0,
        .tree = &tree,
        .render_target_texture_id = 99,
        .world_origin = .{ 2.0, 1.0, 0.0 },
        .world_right = .{ 1.0, 0.0, 0.0 },
        .world_up = .{ 0.0, 1.0, 0.0 },
        .world_width = 4.0,
        .world_height = 2.0,
    });

    // Center hit.
    const center_hit = reg.raycastWorldPlanar(world_surf, .{ 2.0, 1.0, 5.0 }, .{ 0.0, 0.0, -2.0 }).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), center_hit.u, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), center_hit.v, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), center_hit.local_x, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 200.0), center_hit.local_y, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), center_hit.distance, 1e-5);

    // Top-left corner (u=0, v=0) -> x = 2 - 2 = 0, y = 1 + 1 = 2.
    const tl_hit = reg.raycastWorldPlanar(world_surf, .{ 0.0, 2.0, 3.0 }, .{ 0.0, 0.0, -1.0 }).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tl_hit.u, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tl_hit.v, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tl_hit.local_x, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tl_hit.local_y, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), tl_hit.distance, 1e-5);

    // Bottom-right corner (u=1, v=1) -> x = 2 + 2 = 4, y = 1 - 1 = 0.
    const br_hit = reg.raycastWorldPlanar(world_surf, .{ 4.0, 0.0, 4.0 }, .{ 0.0, 0.0, -1.0 }).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), br_hit.u, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), br_hit.v, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 800.0), br_hit.local_x, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), br_hit.local_y, 1e-3);

    // Out-of-bounds, behind ray, and parallel raycasts return null.
    try std.testing.expect(reg.raycastWorldPlanar(world_surf, .{ 4.5, 1.0, 5.0 }, .{ 0.0, 0.0, -1.0 }) == null);
    try std.testing.expect(reg.raycastWorldPlanar(world_surf, .{ 2.0, 1.0, -5.0 }, .{ 0.0, 0.0, -1.0 }) == null);
    try std.testing.expect(reg.raycastWorldPlanar(world_surf, .{ 2.0, 1.0, 5.0 }, .{ 1.0, 0.0, 0.0 }) == null);

    // Inactive surface returns null.
    reg.resolve(world_surf).?.active = false;
    try std.testing.expect(reg.raycastWorldPlanar(world_surf, .{ 2.0, 1.0, 5.0 }, .{ 0.0, 0.0, -1.0 }) == null);
}

test "ComponentTemplate scoped IDs across 100 instances, slots, props, and mount/unmount hooks" {
    const HookState = struct {
        mounts: usize = 0,
        unmounts: usize = 0,
        last_int_prop: i64 = 0,
        last_float_prop: f64 = 0,
    };
    var hook_state = HookState{};

    const card_children = [_]ui_core.template.TemplateNodeDesc{
        .{ .scoped_id = "icon", .kind = .panel },
        .{ .scoped_id = "label", .kind = .label, .text = "Default", .text_prop = "title" },
        .{
            .scoped_id = "btn",
            .kind = .button,
            .text = "Select",
            .action = "select",
            .action_prop = "action",
            .focusable = true,
            .disabled_prop = "disabled",
        },
        .{
            .scoped_id = "slot_host",
            .kind = .panel,
            .slot_name = "extra",
        },
    };

    const card_template = ui_core.template.ComponentTemplate{
        .name = "ItemCard",
        .root = .{
            .scoped_id = "card_root",
            .kind = .panel,
            .bg_color_prop = "bg",
            .children = &card_children,
        },
        .hook_ctx = &hook_state,
        .on_mount = struct {
            fn call(
                ctx: ?*anyopaque,
                _: *ui_core.template.ComponentInstance,
                _: *ui_core.UiTree,
                props: []const ui_core.template.PropEntry,
            ) anyerror!void {
                const st: *HookState = @ptrCast(@alignCast(ctx.?));
                st.mounts += 1;
                if (ui_core.template.findProp(props, "count")) |v| {
                    if (v == .int) st.last_int_prop = v.int;
                }
                if (ui_core.template.findProp(props, "weight")) |v| {
                    if (v == .float) st.last_float_prop = v.float;
                }
            }
        }.call,
        .on_unmount = struct {
            fn call(
                ctx: ?*anyopaque,
                _: *ui_core.template.ComponentInstance,
                _: *ui_core.UiTree,
            ) void {
                const st: *HookState = @ptrCast(@alignCast(ctx.?));
                st.unmounts += 1;
            }
        }.call,
    };

    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    var reg = ui_core.template.ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit(null);

    const list_root = try tree.createNode(null, .{ .id = "inventory_list", .kind = .panel });

    var scope_ids: [100]u64 = undefined;
    var btn_node_ids: [100]ui_core.UiNodeId = undefined;

    for (0..100) |i| {
        var key_buf: [24]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "item_{d}", .{i});
        var title_buf: [24]u8 = undefined;
        const title = try std.fmt.bufPrint(&title_buf, "Item #{d}", .{i});

        const props = [_]ui_core.template.PropEntry{
            .{ .name = "title", .value = .{ .string = title } },
            .{ .name = "action", .value = .{ .string = "equip" } },
            .{ .name = "count", .value = .{ .int = @intCast(i) } },
            .{ .name = "weight", .value = .{ .float = 1.5 } },
            .{ .name = "disabled", .value = .{ .boolean = (i % 2 == 1) } },
            .{ .name = "bg", .value = .{ .color = .{ .r = 0.2, .g = 0.3, .b = 0.4, .a = 1.0 } } },
        };

        const inst = try reg.instantiate(&tree, list_root, &card_template, .{
            .props = &props,
            .stable_key = key,
        });
        scope_ids[i] = inst.scope.scope_id;
        btn_node_ids[i] = reg.findInScope(scope_ids[i], "btn").?;
        try std.testing.expect(reg.findInScope(scope_ids[i], "icon") != null);
        try std.testing.expect(reg.findInScope(scope_ids[i], "label") != null);
    }

    try std.testing.expectEqual(@as(usize, 100), hook_state.mounts);
    try std.testing.expectEqual(@as(i64, 99), hook_state.last_int_prop);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), hook_state.last_float_prop, 1e-6);

    // Scoped IDs never collided in UiTree.id_index, and each instance's "btn" is distinct.
    try std.testing.expect(tree.findById("btn") == null);
    try std.testing.expect(btn_node_ids[0].index != btn_node_ids[99].index);

    const lbl_12_idx = tree.resolveId(reg.findInScope(scope_ids[12], "label").?).?;
    try std.testing.expectEqualStrings("Item #12", tree.nodes.items[lbl_12_idx].text);
    const btn_13_idx = tree.resolveId(btn_node_ids[13]).?;
    try std.testing.expect(tree.nodes.items[btn_13_idx].disabled);

    // Duplicate stable_key is rejected cleanly.
    try std.testing.expectError(
        ui_core.template.TemplateError.DuplicateStableKey,
        reg.instantiate(&tree, list_root, &card_template, .{ .stable_key = "item_0" }),
    );

    // Slot injection via both node_idx reparenting and builder callback.
    const prebuilt_badge = try tree.createNode(null, .{ .id = "prebuilt_badge", .kind = .label, .text = "NEW" });
    const slotted_inst = try reg.instantiate(&tree, list_root, &card_template, .{
        .stable_key = "slotted_card",
        .slots = &.{
            .{ .name = "extra", .node_idx = prebuilt_badge },
            .{
                .name = "extra",
                .builder = struct {
                    fn build(_: ?*anyopaque, t: *ui_core.UiTree, parent: usize, _: []const ui_core.template.PropEntry) anyerror!void {
                        _ = try t.createNode(parent, .{ .id = "", .kind = .label, .text = "BuiltSlot" });
                    }
                }.build,
            },
        },
    });
    const slot_host_idx = slotted_inst.scope.resolveNode(&tree, "slot_host").?;
    try std.testing.expectEqual(@as(usize, 2), tree.nodes.items[slot_host_idx].children.items.len);
    try std.testing.expectEqual(@as(?usize, slot_host_idx), tree.nodes.items[prebuilt_badge].parent);

    // Unmount by key invokes on_unmount and removes subtree from UiTree.
    try std.testing.expect(reg.unmountByKey(&tree, "item_0"));
    try std.testing.expectEqual(@as(usize, 1), hook_state.unmounts);
    try std.testing.expect(reg.findByKey("item_0") == null);
    try std.testing.expect(tree.resolveId(btn_node_ids[0]) == null);
}

test "UiCanvas input validation, tessellation caps, and clip-depth safety" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    var cv = ui_core.canvas.UiCanvas.init(alloc, &cmds);

    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const red = graphics.Color{ .r = 1.0, .g = 0.0, .b = 0.0, .a = 1.0 };

    // Non-finite inputs and negative/zero dimensions are safely ignored.
    cv.translate(nan, 10.0);
    cv.scale(inf, 1.0);
    cv.rotate(nan);
    cv.transform(1, 0, 0, 1, -inf, 0);
    cv.setOpacity(nan);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cv.state.opacity, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cv.state.matrix[4], 1e-6);

    try cv.fillRect(nan, 0, 10, 10, red);
    try cv.fillRect(0, 0, -5, 10, red);
    try cv.drawCircle(0, 0, -1, 16, red);
    try cv.drawArc(0, 0, 0, 0, 1, 16, 2, red);
    try cv.drawBezierCubic(0, 0, 1, 1, 2, 2, nan, 3, 16, 2, red);
    try cv.fillTriangle(0, 0, 1, 0, 0, inf, red);
    try std.testing.expectEqual(@as(usize, 0), cmds.items.len);

    // Huge distances/segment counts are clamped by MAX_TESSELLATION_STEPS without OOM or hang.
    try cv.drawLine(0.0, 0.0, 1_000_000.0, 1_000_000.0, 2.0, red);
    try std.testing.expect(cmds.items.len <= ui_core.canvas.MAX_TESSELLATION_STEPS + 1);
    cmds.clearRetainingCapacity();

    // Clip depth safety across save() / restore() / popClip().
    try cv.pushClip(0, 0, 200, 200);
    try std.testing.expectEqual(@as(usize, 1), cv.state.clip_depth);
    try cv.save();
    // Cannot pop a clip pushed before save().
    try std.testing.expectError(error.ClipStackUnderflow, cv.popClip());
    try std.testing.expectEqual(@as(usize, 1), cv.state.clip_depth);

    // Can push & pop a clip inside save(), and unpopped clips are cleaned up by restore().
    try cv.pushClip(10, 10, 50, 50);
    try std.testing.expectEqual(@as(usize, 2), cv.state.clip_depth);
    try cv.popClip();
    try std.testing.expectEqual(@as(usize, 1), cv.state.clip_depth);

    try cv.pushClip(20, 20, 30, 30);
    try std.testing.expectEqual(@as(usize, 2), cv.state.clip_depth);
    try cv.restore();
    try std.testing.expectEqual(@as(usize, 1), cv.state.clip_depth);
    try cv.popClip();
    try std.testing.expectEqual(@as(usize, 0), cv.state.clip_depth);
    try std.testing.expectError(error.ClipStackUnderflow, cv.popClip());
}

test "UiCanvas 2D affine transforms, fillTriangle, fillPolygon, drawBezierCubic, and Path2D mesh_2d" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    var cv = ui_core.canvas.UiCanvas.init(alloc, &cmds);
    const col = graphics.Color{ .r = 0.2, .g = 0.6, .b = 0.9, .a = 1.0 };

    // Rotate 90 deg around (10, 0): point (5, 0) -> (10, 5)
    try cv.save();
    cv.translate(10.0, 0.0);
    cv.rotate(std.math.pi * 0.5);
    try cv.fillTriangle(0.0, 0.0, 5.0, 0.0, 0.0, 5.0, col);
    // Rotated fillRect emits mesh_2d instead of axis-aligned rect
    try cv.fillRect(0.0, 0.0, 10.0, 4.0, col);
    try cv.restore();

    try std.testing.expectEqual(@as(usize, 2), cmds.items.len);
    try std.testing.expect(cmds.items[0] == .mesh_2d);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), cmds.items[0].mesh_2d.vertices[0].x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cmds.items[0].mesh_2d.vertices[0].y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), cmds.items[0].mesh_2d.vertices[1].x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), cmds.items[0].mesh_2d.vertices[1].y, 1e-4);
    try std.testing.expect(cmds.items[1] == .mesh_2d);
    try std.testing.expectEqual(@as(usize, 6), cmds.items[1].mesh_2d.indices.len);

    // Concave L-shaped polygon -> single batched mesh_2d with (6 - 2) * 3 = 12 indices
    cmds.clearRetainingCapacity();
    const l_poly = [_][2]f32{
        .{ 0, 0 },
        .{ 40, 0 },
        .{ 40, 10 },
        .{ 10, 10 },
        .{ 10, 40 },
        .{ 0, 40 },
    };
    try cv.fillPolygon(&l_poly, col);
    try std.testing.expectEqual(@as(usize, 1), cmds.items.len);
    try std.testing.expect(cmds.items[0] == .mesh_2d);
    try std.testing.expectEqual(@as(usize, 12), cmds.items[0].mesh_2d.indices.len);

    // drawBezierCubic
    cmds.clearRetainingCapacity();
    try cv.drawBezierCubic(0, 0, 20, 40, 40, -40, 60, 0, 12, 2.0, col);
    try std.testing.expect(cmds.items.len >= 12);

    // Path2D fillPath + strokePath with caps & joins emit single batched mesh_2d each
    var path = ui_core.canvas.Path2D.init(std.testing.allocator);
    defer path.deinit();
    try path.moveTo(10, 10);
    try path.lineTo(80, 10);
    try path.quadraticTo(100, 10, 100, 30);
    try path.cubicTo(100, 60, 60, 80, 40, 80);
    try path.arc(40, 50, 15, 0.0, std.math.pi * 0.5);
    try path.close();

    cmds.clearRetainingCapacity();
    try cv.fillPath(&path, col);
    try std.testing.expectEqual(@as(usize, 1), cmds.items.len);
    try std.testing.expect(cmds.items[0] == .mesh_2d);
    try std.testing.expect(cmds.items[0].mesh_2d.indices.len >= 3);
    try std.testing.expectEqual(@as(usize, 0), cmds.items[0].mesh_2d.indices.len % 3);

    cmds.clearRetainingCapacity();
    try cv.strokePath(&path, 4.0, .round, .miter, col);
    try std.testing.expectEqual(@as(usize, 1), cmds.items.len);
    try std.testing.expect(cmds.items[0] == .mesh_2d);
    try std.testing.expect(cmds.items[0].mesh_2d.indices.len >= 6);
    try std.testing.expectEqual(@as(usize, 0), cmds.items[0].mesh_2d.indices.len % 3);

    // Open path with square cap & bevel join
    var open_path = ui_core.canvas.Path2D.init(std.testing.allocator);
    defer open_path.deinit();
    try open_path.moveTo(0, 0);
    try open_path.lineTo(30, 0);
    try open_path.lineTo(30, 30);

    cmds.clearRetainingCapacity();
    try cv.strokePath(&open_path, 6.0, .square, .bevel, col);
    try std.testing.expectEqual(@as(usize, 1), cmds.items.len);
    try std.testing.expect(cmds.items[0] == .mesh_2d);
    try std.testing.expectEqual(@as(usize, 0), cmds.items[0].mesh_2d.indices.len % 3);

    // Round join
    cmds.clearRetainingCapacity();
    try cv.strokePath(&open_path, 6.0, .butt, .round, col);
    try std.testing.expectEqual(@as(usize, 1), cmds.items.len);
    try std.testing.expect(cmds.items[0] == .mesh_2d);
    try std.testing.expectEqual(@as(usize, 0), cmds.items[0].mesh_2d.indices.len % 3);
}

test "UiTree runtime hooks: measure, arrange, paint skip-chrome, and destroy" {
    const HookState = struct {
        target_id: ui_core.UiNodeId = .{ .index = 0, .generation = 0 },
        measured: bool = false,
        arranged_rect: ui_core.UiRect = .{},
        painted: bool = false,
        destroyed_count: usize = 0,
        was_alive_on_destroy: bool = false,
        tree_ptr: ?*const ui_core.UiTree = null,
    };
    var state = HookState{};
    const Callbacks = struct {
        fn measure(ctx: ?*anyopaque, _: *const ui_core.UiTree, nid: ui_core.UiNodeId, _: f32, _: f32) ?ui_core.behavior.MeasureResult {
            const st: *HookState = @ptrCast(@alignCast(ctx.?));
            if (nid == st.target_id) {
                st.measured = true;
                return .{ .width = 135.0, .height = 55.0 };
            }
            return null;
        }
        fn arrange(ctx: ?*anyopaque, _: *ui_core.UiTree, nid: ui_core.UiNodeId, rect: ui_core.UiRect) void {
            const st: *HookState = @ptrCast(@alignCast(ctx.?));
            if (nid == st.target_id) st.arranged_rect = rect;
        }
        fn paint(ctx: ?*anyopaque, alloc: std.mem.Allocator, _: *const ui_core.UiTree, nid: ui_core.UiNodeId, rect: ui_core.UiRect, out_cmds: *std.ArrayList(graphics.DrawCommand)) anyerror!bool {
            const st: *HookState = @ptrCast(@alignCast(ctx.?));
            if (nid == st.target_id) {
                st.painted = true;
                try out_cmds.append(alloc, .{ .rect = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height, .color = .{ .r = 0, .g = 1, .b = 0, .a = 1 } } });
                return true; // skip default chrome
            }
            return false;
        }
        fn destroy(ctx: ?*anyopaque, nid: ui_core.UiNodeId) void {
            const st: *HookState = @ptrCast(@alignCast(ctx.?));
            st.destroyed_count += 1;
            if (nid == st.target_id) {
                if (st.tree_ptr) |t| {
                    st.was_alive_on_destroy = t.resolveId(nid) != null;
                }
            }
        }
    };

    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    state.tree_ptr = &tree;
    tree.hook_ctx = &state;
    tree.measure_hook = Callbacks.measure;
    tree.arrange_hook = Callbacks.arrange;
    tree.paint_hook = Callbacks.paint;
    tree.destroy_hook = Callbacks.destroy;

    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel, .style = .{ .width = 400, .height = 300, .padding = 0 } });
    const leaf = try tree.createNode(root, .{ .id = "leaf", .kind = .panel, .style = .{ .min_height = 0, .bg_color = .{ .r = 1, .g = 0, .b = 0, .a = 1 } } });
    state.target_id = tree.idOf(leaf).?;

    tree.layoutTree(400, 300);
    try std.testing.expect(state.measured);
    try std.testing.expectApproxEqAbs(@as(f32, 135.0), state.arranged_rect.width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 55.0), state.arranged_rect.height, 1e-4);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);
    try std.testing.expect(state.painted);
    // Root emits 1 rect, leaf paint_hook returns true -> only its custom green rect, not default red rect
    try std.testing.expectEqual(@as(usize, 2), cmds.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cmds.items[1].rect.color.g, 1e-5);

    tree.clearChildren(root);
    try std.testing.expectEqual(@as(usize, 1), state.destroyed_count);
    try std.testing.expect(state.was_alive_on_destroy);
}

test "Grid row_span & col_span sizing and >64 column grid" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const grid = try tree.createNode(null, .{
        .id = "g",
        .kind = .panel,
        .style = .{
            .layout_mode = .grid,
            .padding = 0,
            .width = 210,
            .height = 210,
            .grid = .{ .columns = 2, .column_gap = 10, .row_gap = 10, .cell_width = 100, .cell_height = 50 },
        },
    });
    const tall = try tree.createNode(grid, .{
        .id = "tall",
        .kind = .panel,
        .style = .{ .col_span = 1, .row_span = 2, .height_spec = .{ .grow = 1.0 } },
    });
    const wide = try tree.createNode(grid, .{
        .id = "wide",
        .kind = .panel,
        .style = .{ .col_span = 2, .row_span = 1, .width_spec = .{ .grow = 1.0 }, .height = 50 },
    });

    tree.layoutTree(400, 400);
    // tall: 1 col (100), 2 rows (50*2 + 10 = 110)
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), tree.nodes.items[tall].layout.width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 110.0), tree.nodes.items[tall].layout.height, 1e-4);
    // wide: pushed to row 2 (y = 50+10+50+10 = 120), width = 100*2 + 10 = 210
    try std.testing.expectApproxEqAbs(@as(f32, 210.0), tree.nodes.items[wide].layout.width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 120.0), tree.nodes.items[wide].layout.y, 1e-4);

    // >64 column grid
    const wide_grid = try tree.createNode(null, .{
        .id = "wg",
        .kind = .panel,
        .style = .{
            .layout_mode = .grid,
            .padding = 0,
            .width = 700,
            .height = 100,
            .grid = .{ .columns = 70, .column_gap = 0, .row_gap = 0, .cell_width = 10, .cell_height = 20 },
        },
    });
    const c_span = try tree.createNode(wide_grid, .{ .id = "c_span", .kind = .panel, .style = .{ .col_span = 1, .row_span = 2, .height = 40 } });
    _ = c_span;
    tree.layoutTree(800, 400);
}

test "UiPaintContext, ImageFit.cover clipping, paint_extra transform/opacity, and fonts/materials forwarding" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const root = try tree.createNode(null, .{
        .id = "root",
        .kind = .panel,
        .style = .{
            .width = 200,
            .height = 100,
            .opacity = 0.5,
            .transform = .{ .translate_x = 10, .translate_y = 20 },
            .material_id = 77,
            .material_params = .{ 1, 2, 3, 4 },
            .material_tint = .{ .r = 0.8, .g = 0.7, .b = 0.6, .a = 1.0 },
            .font_id = 99,
        },
        .text = "Hi",
        .paint_extra = .{ .gradient = .{ .kind = .linear_horizontal, .stops = .{ .{ .r = 1, .g = 0, .b = 0, .a = 1 }, .{ .r = 0, .g = 0, .b = 1, .a = 1 }, .{ .r = 0, .g = 0, .b = 0, .a = 1 }, .{ .r = 0, .g = 0, .b = 0, .a = 1 } } } },
    });
    _ = try tree.createNode(root, .{
        .id = "img",
        .kind = .panel,
        .style = .{ .width = 80, .height = 40, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 }, .material_id = 88 },
        .paint_extra = .{ .image = .{ .texture_id = 5, .width = 100, .height = 200, .fit = .cover } },
    });

    tree.layoutTree(400, 400);
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);

    // Check root rect material_id + translated draw_rect + opacity
    try std.testing.expect(cmds.items[0] == .rect);
    try std.testing.expectEqual(@as(u64, 77), cmds.items[0].rect.material_id);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), cmds.items[0].rect.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), cmds.items[0].rect.y, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), cmds.items[0].rect.color.a, 1e-4);

    // Check gradient_rect uses draw_rect and eff_opacity
    try std.testing.expect(cmds.items[1] == .gradient_rect);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), cmds.items[1].gradient_rect.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), cmds.items[1].gradient_rect.stops[0].a, 1e-4);

    // Check text forwards font_id
    try std.testing.expect(cmds.items[2] == .text);
    try std.testing.expectEqual(@as(u64, 99), cmds.items[2].text.font_id);

    // Check ImageFit.cover emits clip_push -> image (material_id=88) -> clip_pop
    var found_cover_clip = false;
    for (cmds.items, 0..) |cmd, i| {
        if (cmd == .image and cmd.image.texture_id == 5) {
            try std.testing.expectEqual(@as(u64, 88), cmd.image.material_id);
            try std.testing.expect(i > 0 and cmds.items[i - 1] == .clip_push);
            try std.testing.expect(i + 1 < cmds.items.len and cmds.items[i + 1] == .clip_pop);
            found_cover_clip = true;
        }
    }
    try std.testing.expect(found_cover_clip);
}

test "Portals escape ancestor clip_children and paint in layer order while keeping parent" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const parent = try tree.createNode(null, .{
        .id = "clipped",
        .kind = .panel,
        .style = .{ .width = 100, .height = 50, .clip_children = true, .padding = 0 },
    });
    const normal_child = try tree.createNode(parent, .{
        .id = "normal",
        .kind = .panel,
        .style = .{ .width = 80, .height = 20 },
    });
    const portal_child = try tree.createNode(parent, .{
        .id = "portal",
        .kind = .button,
        .style = .{
            .is_portal = true,
            .layer = .overlay,
            .position = .absolute,
            .left = 150,
            .top = 10,
            .width = 60,
            .height = 30,
        },
    });
    _ = normal_child;

    tree.layoutTree(400, 400);
    // Parent relationship preserved for EventRouter
    try std.testing.expectEqual(@as(?usize, parent), tree.nodes.items[portal_child].parent);

    // Hit test outside clipped parent bounds still hits portal
    try std.testing.expectEqual(@as(?usize, portal_child), tree.hitTest(170, 25));

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);

    // Portal rect must be emitted AFTER parent's clip_pop
    var clip_pop_idx: ?usize = null;
    var portal_rect_idx: ?usize = null;
    for (cmds.items, 0..) |cmd, i| {
        if (cmd == .clip_pop) clip_pop_idx = i;
        if (cmd == .rect and @abs(cmd.rect.x - 150.0) < 1e-3) portal_rect_idx = i;
    }
    try std.testing.expect(clip_pop_idx != null and portal_rect_idx != null);
    try std.testing.expect(portal_rect_idx.? > clip_pop_idx.?);
}

test "UiTree setScale applies ui_scale consistently across paint, screenToUi, hitTest, and resolveFontScale" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const btn = try tree.createNode(null, .{
        .id = "btn",
        .kind = .button,
        .text = "Scale",
        .style = .{ .width = 100, .height = 40, .font_scale = 2.0 },
    });
    tree.layoutTree(400, 400);

    // At 1.0, screenToUi is identity and resolveFontScale is 2.0
    const p1 = tree.screenToUi(50, 20);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), p1.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), tree.resolveFontScale(tree.nodes.items[btn].style), 1e-5);

    // Set scale to 2.0
    tree.setScale(2.0);
    try std.testing.expect(tree.dirty.layout);
    tree.layoutIfDirty(400, 400);

    const p2 = tree.screenToUi(160, 60);
    try std.testing.expectApproxEqAbs(@as(f32, 80.0), p2.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 30.0), p2.y, 1e-5);
    try std.testing.expectEqual(@as(?usize, btn), tree.hitTest(160, 60));
    try std.testing.expectEqual(@as(?usize, null), tree.hitTest(250, 60));
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), tree.resolveFontScale(tree.nodes.items[btn].style), 1e-5);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);
    try std.testing.expect(cmds.items[0] == .rect);
    try std.testing.expectApproxEqAbs(@as(f32, 200.0), cmds.items[0].rect.width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 80.0), cmds.items[0].rect.height, 1e-4);
    try std.testing.expect(cmds.items[1] == .text);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), cmds.items[1].text.scale, 1e-4);
}

test "ComponentRegistry.instantiate rolls back transactionally on failing slot builder and OOM" {
    const SlotFail = struct {
        fn build(_: ?*anyopaque, tree: *ui_core.UiTree, slot_parent_idx: usize, _: []const ui_core.template.PropEntry) anyerror!void {
            _ = try tree.createNode(slot_parent_idx, .{ .id = "", .kind = .label, .text = "Partial" });
            return error.SlotBuildFailed;
        }
    };

    const tmpl = ui_core.template.ComponentTemplate{
        .name = "failing_card",
        .root = .{
            .scoped_id = "card",
            .kind = .panel,
            .children = &.{
                .{ .scoped_id = "slot_box", .kind = .panel, .slot_name = "body" },
            },
        },
    };

    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    var reg = ui_core.template.ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit(&tree);

    try std.testing.expectError(error.SlotBuildFailed, reg.instantiate(&tree, null, &tmpl, .{
        .stable_key = "fail_key",
        .slots = &.{.{ .name = "body", .builder = SlotFail.build }},
    }));
    try std.testing.expectEqual(@as(usize, 0), tree.nodeCount());
    try std.testing.expect(reg.findByKey("fail_key") == null);

    // Also verify OOM rollback with FailingAllocator on registry.
    var fail_alloc = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    var oom_reg = ui_core.template.ComponentRegistry.init(fail_alloc.allocator());
    defer oom_reg.deinit(&tree);

    try std.testing.expectError(error.OutOfMemory, oom_reg.instantiate(&tree, null, &tmpl, .{
        .stable_key = "oom_key",
    }));
    try std.testing.expectEqual(@as(usize, 0), tree.nodeCount());
}

test "ComponentRegistry.deinit and UiRuntime.onDestroyHook invoke on_unmount" {
    const Hooks = struct {
        unmounts: usize = 0,
        fn onUnmount(ctx: ?*anyopaque, _: *ui_core.template.ComponentInstance, _: *ui_core.UiTree) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.unmounts += 1;
        }
    };
    var hooks = Hooks{};
    const tmpl = ui_core.template.ComponentTemplate{
        .name = "auto_unmount",
        .root = .{ .scoped_id = "root", .kind = .panel },
        .on_unmount = Hooks.onUnmount,
        .hook_ctx = &hooks,
    };

    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();
    rt.bindTreeHooks();

    const inst1 = try rt.components.instantiate(&rt.tree, null, &tmpl, .{ .stable_key = "k1" });
    const root1_idx = rt.tree.resolveId(inst1.root_id).?;
    rt.tree.removeSubtree(root1_idx);
    try std.testing.expectEqual(@as(usize, 1), hooks.unmounts);
    try std.testing.expect(rt.components.findByKey("k1") == null);

    _ = try rt.components.instantiate(&rt.tree, null, &tmpl, .{ .stable_key = "k2" });
    rt.components.unmountAll(&rt.tree);
    try std.testing.expectEqual(@as(usize, 2), hooks.unmounts);
}

test "em, rem and rem font sizes follow the font and the root size" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel, .style = .{ .padding = 0, .width = 400, .height = 300 } });
    const box = try tree.createNode(root, .{
        .id = "box",
        .kind = .panel,
        .style = .{ .font_size_px = 20, .width_spec = .{ .em = 3 }, .height_spec = .{ .rem = 2 }, .min_height = 0 },
    });
    const text = try tree.createNode(root, .{ .id = "text", .kind = .label, .text = "x", .style = .{ .font_size_rem = 1.5, .width_spec = .{ .em = 1 } } });
    tree.layoutTree(400, 300);
    try std.testing.expectApproxEqAbs(@as(f32, 60), tree.nodes.items[box].layout.width, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 32), tree.nodes.items[box].layout.height, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 24), tree.nodes.items[text].layout.width, 1e-3);

    tree.setRootFontSize(20);
    tree.layoutTree(400, 300);
    try std.testing.expectApproxEqAbs(@as(f32, 60), tree.nodes.items[box].layout.width, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 40), tree.nodes.items[box].layout.height, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 30), tree.nodes.items[text].layout.width, 1e-3);
}

test "a fixed node keeps its viewport place while its ancestors scroll, transform and clip" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const list = try tree.createNode(null, .{
        .id = "list",
        .kind = .panel,
        .scrollable = true,
        .style = .{ .position = .absolute, .left = 50, .top = 50, .width = 100, .height = 100, .padding = 0, .clip_children = true, .transform = .{ .translate_x = 30, .scale_x = 2, .scale_y = 2 } },
    });
    const row = try tree.createNode(list, .{ .id = "row", .kind = .panel, .style = .{ .height = 400, .padding = 0 } });
    const fixed = try tree.createNode(row, .{
        .id = "fixed",
        .kind = .button,
        .style = .{ .position = .fixed, .right = 10, .bottom = 20, .width = 40, .height = 30, .bg_color = .{ .r = 1, .g = 0, .b = 0 } },
    });
    tree.nodes.items[list].scroll_y = 120;
    tree.layoutTree(800, 600);
    const r = tree.nodes.items[fixed].layout;
    try std.testing.expectEqual(ui_core.Rect{ .x = 750, .y = 550, .width = 40, .height = 30 }, r);
    // It does not take room in the flow of its parent, and it is hit outside the parent.
    try std.testing.expectEqual(@as(f32, 400), tree.nodes.items[list].content_height);
    try std.testing.expectEqual(@as(?usize, fixed), tree.hitTest(760, 560));
    try std.testing.expectEqual(@as(f32, 1), tree.computeAccumulatedTransform(fixed).scale_x);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);
    var depth: usize = 0;
    var seen = false;
    for (cmds.items) |cmd| switch (cmd) {
        .clip_push => depth += 1,
        .clip_pop => depth -= 1,
        .rect => |rect| if (rect.color.r == 1) {
            seen = true;
            try std.testing.expectEqual(@as(usize, 0), depth);
            try std.testing.expectEqual(@as(f32, 750), rect.x);
        },
        else => {},
    };
    try std.testing.expect(seen);

    tree.setVisibility(row, false);
    try std.testing.expect(tree.hitTest(760, 560) != fixed);
}

test "rich text places images and child nodes on the line" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const text = try tree.createNode(null, .{
        .id = "text",
        .kind = .label,
        .rich_text = true,
        .text = "ab[image=7 30x40]cd[node=chip]\n[image=9]",
        .style = .{ .position = .absolute, .left = 0, .top = 0, .width = 400, .padding = 0, .min_height = 0, .font_scale = 2 },
    });
    const chip = try tree.createNode(text, .{ .id = "chip", .kind = .button, .style = .{ .position = .in_text, .width = 50, .height = 20, .min_height = 0 } });
    tree.layoutTree(800, 600);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);
    var images: [2]@FieldType(graphics.DrawCommand, "image") = undefined;
    var texts: [2]@FieldType(graphics.DrawCommand, "text") = undefined;
    var image_count: usize = 0;
    var text_count: usize = 0;
    for (cmds.items) |cmd| switch (cmd) {
        .image => |im| {
            images[image_count] = im;
            image_count += 1;
        },
        .text => |t| {
            texts[text_count] = t;
            text_count += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 2), image_count);
    try std.testing.expectEqual(@as(usize, 2), text_count);
    // Text is 16 high at scale 2. The first line is as high as the image, and the rest is centered on it.
    const two_letters = images[0].x;
    try std.testing.expect(two_letters > 0);
    try std.testing.expectEqual(@as(f32, 12), texts[0].y);
    try std.testing.expectEqual(two_letters + 30, texts[1].x);
    const at = tree.nodes.items[chip].layout;
    try std.testing.expectApproxEqAbs(two_letters * 2 + 30, at.x, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 10), at.y, 1e-3);
    try std.testing.expectEqual(@as(?usize, chip), tree.hitTest(at.x + 5, at.y + 5));
    try std.testing.expectEqual(@as(f32, 44), images[1].y);
    try std.testing.expectEqual(@as(f32, 16), images[1].height);
    try std.testing.expectEqual(@as(f32, 60), tree.nodes.items[text].layout.height);

    // Bad markup stays text.
    var it: ui_core.rich_text.Iterator = .{ .input = "[image=x][image=1 2]" };
    try std.testing.expectEqualStrings("[image=x][image=1 2]", it.next().?.text.slice);
    try std.testing.expectEqual(@as(?ui_core.rich_text.RichTextSpan, null), it.next());
}

test "rich text wraps between words and keeps its colors, images and height" {
    const a = std.testing.allocator;
    var tree = ui_core.UiTree.init(a);
    defer tree.deinit();
    // Each character is 6 wide.
    tree.measure_text_with_font_fn = struct {
        fn width(_: ?*anyopaque, _: u64, text: []const u8, scale: f32) f32 {
            return @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len)) * 6 * scale;
        }
    }.width;
    const Line = struct { y: f32, text: []const u8 };
    const cases = [_]struct { text: []const u8, letters: f32, lines: []const Line }{
        // Lines are 8 high with 2 between them.
        .{ .text = "one two six", .letters = 7, .lines = &.{ .{ .y = 0, .text = "one two" }, .{ .y = 10, .text = "six" } } },
        // A word of two colors stays whole.
        .{ .text = "one tw[color=#FF0000]o[/color] six", .letters = 5, .lines = &.{ .{ .y = 0, .text = "one" }, .{ .y = 10, .text = "tw" }, .{ .y = 10, .text = "o" }, .{ .y = 20, .text = "six" } } },
        // A word that is too long is cut, and always by whole characters.
        .{ .text = "açãoaçã", .letters = 4, .lines = &.{ .{ .y = 0, .text = "ação" }, .{ .y = 10, .text = "açã" } } },
        // A space at the end of a line passes the edge instead of starting an empty line.
        .{ .text = "one \ntwo ", .letters = 3, .lines = &.{ .{ .y = 0, .text = "one " }, .{ .y = 10, .text = "two " } } },
        .{ .text = "one [color=#FF0000] [/color]", .letters = 3, .lines = &.{ .{ .y = 0, .text = "one " }, .{ .y = 0, .text = " " } } },
        // An image goes to the next line when it does not fit, and makes it higher.
        .{ .text = "ab[image=1 8x18]", .letters = 2, .lines = &.{.{ .y = 0, .text = "ab" }} },
    };
    for (cases) |case| {
        const node = try tree.createNode(null, .{
            .id = "text",
            .kind = .label,
            .rich_text = true,
            .text = case.text,
            .style = .{ .position = .absolute, .left = 0, .top = 0, .width = case.letters * 6, .padding = 0, .min_height = 0, .font_scale = 1, .text_overflow = .wrap },
        });
        defer tree.removeSubtree(node);
        tree.layoutTree(800, 600);
        var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
        defer cmds.deinit(a);
        try tree.paint(a, &cmds);
        var line: usize = 0;
        var last: f32 = 0;
        for (cmds.items) |cmd| switch (cmd) {
            .text => |t| {
                try std.testing.expectEqualStrings(case.lines[line].text, t.content);
                try std.testing.expectEqual(case.lines[line].y, t.y);
                last = t.y + 8;
                line += 1;
            },
            .image => |image| {
                try std.testing.expectEqual([2]f32{ 0, 10 }, [2]f32{ image.x, image.y });
                last = image.y + image.height;
            },
            else => {},
        };
        try std.testing.expectEqual(case.lines.len, line);
        try std.testing.expectEqual(last, tree.nodes.items[node].layout.height);
    }
}

test "elliptical radii reach the draw command and scale with the UI" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    tree.ui_scale = 2;
    _ = try tree.createNode(null, .{ .id = "e", .kind = .panel, .style = .{ .width = 80, .height = 40, .corner_radii = @splat(20), .corner_radii_y = @splat(5) } });
    tree.layoutTree(800, 600);
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);
    try std.testing.expectEqual(@as(f32, 40), cmds.items[0].rounded_rect.corner_radii[0]);
    try std.testing.expectEqual(@as(f32, 10), cmds.items[0].rounded_rect.corner_radii_y.?[0]);
}
