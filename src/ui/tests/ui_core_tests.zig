//! UI Core Package Tests (`src/ui/tests/ui_core_tests.zig`).
//!
//! Validates Phase 6 `UiTree`: 1000+ node layout, spatial hit testing,
//! focus assignment, `ui.action` event emission, and `DrawCommand` paint list.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const text = @import("text");

test "UiTree 1000+ nodes layout, hit testing, focus, click action, and paint list" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(ui_core.module());
    try app.initialize();

    const ActionCatcher = struct {
        fired: bool = false,
        fn onAction(raw: ?*anyopaque, ev: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, ev.payload, "debug.clear")) {
                self.fired = true;
            }
        }
    };
    var catcher = ActionCatcher{};
    _ = try app.events.subscribe(999, "ui.action", ActionCatcher.onAction, &catcher);

    const tree = ui_core.treeOf(&app).?;
    const panel = try tree.createNode(null, .{ .id = "root.panel", .kind = .panel });
    _ = try tree.createNode(panel, .{ .id = "lbl", .kind = .label, .text = "Console" });
    const btn = try tree.createNode(panel, .{
        .id = "btn_clear",
        .kind = .button,
        .text = "Clear",
        .action = "debug.clear",
    });

    for (0..1000) |i| {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "item_{d}", .{i});
        _ = try tree.createNode(panel, .{ .id = id, .kind = .label, .text = "log" });
    }
    try testing.expectEqual(@as(usize, 1003), tree.nodeCount());

    tree.layoutTree(800, 600);
    const btn_rect = tree.nodes.items[btn].layout;
    const hit = tree.handlePointerClick(btn_rect.x + 4, btn_rect.y + 4, &app.events);
    try testing.expectEqual(@as(?usize, btn), hit);
    try testing.expect(tree.nodes.items[btn].focused);

    _ = app.events.drain();
    try testing.expect(catcher.fired);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(testing.allocator);
    try tree.paint(testing.allocator, &cmds);
    try testing.expect(cmds.items.len >= 1003);
}

test "UiTree textbox input, backspace, scrollNode, and clip_rect emission" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(ui_core.module());
    try app.initialize();

    const u_entry = try app.services.getService("engine.ui.tree", 1);
    const tree: *ui_core.UiTree = @ptrCast(@alignCast(@constCast(u_entry.api_ptr)));

    const tb = try tree.createNode(null, .{ .id = "tb", .kind = .textbox, .text = "hi" });
    const list = try tree.createNode(null, .{
        .id = "lst",
        .kind = .virtual_list,
        .style = .{ .height = 40.0, .clip_children = true },
    });
    _ = try tree.createNode(list, .{ .id = "c0", .kind = .label, .text = "row0" });

    tree.layoutTree(400.0, 300.0);
    const tb_rect = tree.nodes.items[tb].layout;
    _ = tree.handlePointerClick(tb_rect.x + 2.0, tb_rect.y + 2.0, &app.events);

    try testing.expect(try tree.handleTextInput("!"));
    try testing.expectEqualStrings("hi!", tree.nodes.items[tb].text);
    try testing.expect(try tree.handleBackspace());
    try testing.expectEqualStrings("hi", tree.nodes.items[tb].text);

    tree.scrollNode(list, 10.0);
    try testing.expectEqual(@as(f32, 10.0), tree.nodes.items[list].scroll_y);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(testing.allocator);
    try tree.paint(testing.allocator, &cmds);

    var saw_clip_open = false;
    var saw_clip_close = false;
    for (cmds.items) |cmd| {
        if (cmd == .clip_push) saw_clip_open = true;
        if (cmd == .clip_pop) saw_clip_close = true;
    }
    try testing.expect(saw_clip_open and saw_clip_close);
}

test "UiTree v2 generational ids, Tab navigation, pointer capture, and overlay layering" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const root = try tree.createNode(null, .{
        .id = "root",
        .kind = .panel,
        .style = .{ .direction = .row, .width = 400, .height = 100 },
    });
    const b1 = try tree.createNode(root, .{ .id = "b1", .kind = .button, .text = "A" });
    const b2 = try tree.createNode(root, .{ .id = "b2", .kind = .button, .text = "B" });
    const ov = try tree.createNode(null, .{
        .id = "overlay",
        .kind = .panel,
        .style = .{ .position = .absolute, .left = 10, .top = 10, .width = 80, .height = 40, .layer = .overlay },
    });

    tree.layoutTree(400, 300);

    // Overlay should win hit testing over base layer at (20, 20).
    try testing.expectEqual(@as(?usize, ov), tree.hitTest(20, 20));

    // Tab navigation cycles focusable nodes.
    try testing.expectEqual(@as(?usize, b1), tree.focusNext(false));
    try testing.expect(tree.nodes.items[b1].focus_visible);
    try testing.expectEqual(@as(?usize, b2), tree.focusNext(false));
    try testing.expectEqual(@as(?usize, b1), tree.focusNext(true));

    // Generational ID invalidates after subtree removal.
    const b2_id = tree.idOf(b2).?;
    try testing.expectEqual(@as(?usize, b2), tree.resolveId(b2_id));
    tree.removeSubtree(b2);
    try testing.expectEqual(@as(?usize, null), tree.resolveId(b2_id));
}

test "UiTree.clear invalidates old handles and destroyed slots are reused" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const a = try tree.createNode(null, .{ .id = "a", .kind = .panel });
    const old_a = tree.idOf(a).?;
    tree.clear();
    // Old handles must stay dead even though the slot index is handed out again.
    try testing.expect(tree.resolveId(old_a) == null);
    const b = try tree.createNode(null, .{ .id = "b", .kind = .panel });
    try testing.expect(tree.resolveId(old_a) == null);
    try testing.expect(tree.resolveId(tree.idOf(b).?) != null);

    // Removing and recreating nodes must not grow the slot array.
    for (0..100) |i| {
        const n = try tree.createNode(b, .{ .id = "", .kind = .panel });
        const h = tree.idOf(n).?;
        tree.removeSubtree(n);
        try testing.expect(tree.resolveId(h) == null);
        _ = i;
    }
    try testing.expect(tree.nodes.items.len <= 3);
    try testing.expectEqual(@as(usize, 1), tree.nodeCount());
}

test "UiTree text editing moves, inserts, and deletes whole UTF-8 code points" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();
    const tb = try tree.createNode(null, .{ .id = "t", .kind = .textbox });
    tree.focused_node = tb;
    try tree.setNodeText(tb, "añ€😀b");

    tree.text_cursor = tree.nodes.items[tb].text.len;
    try testing.expect(try tree.handleBackspace()); // removes 'b'
    try testing.expect(try tree.handleBackspace()); // removes the 4-byte emoji
    try testing.expectEqualStrings("añ€", tree.nodes.items[tb].text);
    try testing.expect(std.unicode.utf8ValidateSlice(tree.nodes.items[tb].text));

    tree.moveTextCursor(-1); // before '€'
    try testing.expectEqual(@as(usize, 3), tree.text_cursor);
    try testing.expect(try tree.handleDelete()); // removes '€' (3 bytes)
    try testing.expectEqualStrings("añ", tree.nodes.items[tb].text);

    // A cursor stranded inside a code point snaps to a boundary before inserting.
    tree.text_cursor = 2; // middle of 'ñ'
    try testing.expect(try tree.handleTextInput("é"));
    try testing.expectEqualStrings("aéñ", tree.nodes.items[tb].text);

    // Invalid UTF-8 never enters the buffer.
    try testing.expect(!(try tree.handleTextInput("\xff\xfe")));
    try testing.expectEqualStrings("aéñ", tree.nodes.items[tb].text);
}

test "UiTree focus: skips hidden subtrees, traps Tab inside a modal, sanitizes stale focus, and handles many nodes" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const page = try tree.createNode(null, .{ .id = "page", .kind = .panel });
    const b1 = try tree.createNode(page, .{ .id = "b1", .kind = .button });
    const hidden_panel = try tree.createNode(page, .{ .id = "hp", .kind = .panel });
    const hidden_btn = try tree.createNode(hidden_panel, .{ .id = "hb", .kind = .button });
    const b2 = try tree.createNode(page, .{ .id = "b2", .kind = .button });
    tree.nodes.items[hidden_panel].style.visible = false;

    // Child of a hidden ancestor is not reachable by Tab even though its own flag is visible.
    try testing.expect(!tree.isEffectivelyVisible(hidden_btn));
    try testing.expectEqual(@as(?usize, b1), tree.focusNext(false));
    try testing.expectEqual(@as(?usize, b2), tree.focusNext(false));
    try testing.expectEqual(@as(?usize, b1), tree.focusNext(false));

    // Focus on a node whose ancestor gets hidden is dropped by sanitizeFocus.
    tree.nodes.items[hidden_panel].style.visible = true;
    tree.setFocus(hidden_btn, true);
    tree.nodes.items[hidden_panel].style.visible = false;
    tree.sanitizeFocus();
    try testing.expect(tree.focused_node == null);
    try testing.expect(!tree.nodes.items[hidden_btn].focused);

    // Modal traps Tab: only its descendants are candidates, and outside focus is cleared.
    const modal = try tree.createNode(null, .{ .id = "m", .kind = .panel, .style = .{ .layer = .modal } });
    const m1 = try tree.createNode(modal, .{ .id = "m1", .kind = .button });
    const m2 = try tree.createNode(modal, .{ .id = "m2", .kind = .button });
    tree.setFocus(b1, true);
    tree.sanitizeFocus();
    try testing.expect(tree.focused_node == null);
    try testing.expectEqual(@as(?usize, m1), tree.focusNext(false));
    try testing.expectEqual(@as(?usize, m2), tree.focusNext(false));
    try testing.expectEqual(@as(?usize, m1), tree.focusNext(false));
    try testing.expectEqual(@as(?usize, m2), tree.focusNext(true)); // reverse wraps within the modal
    tree.nodes.items[modal].style.visible = false;
    try testing.expectEqual(@as(?usize, b1), tree.focusNext(false)); // modal closed: back to page

    // Closing a modal via sanitizeFocus restores the focus that was active before it opened.
    tree.setFocus(b2, true);
    tree.nodes.items[modal].style.visible = true;
    tree.sanitizeFocus();
    try testing.expect(tree.focused_node == null);
    tree.nodes.items[modal].style.visible = false;
    tree.sanitizeFocus();
    try testing.expectEqual(@as(?usize, b2), tree.focused_node);

    // More than 256 focusable nodes: every one is reachable.
    var tree2 = ui_core.UiTree.init(testing.allocator);
    defer tree2.deinit();
    const root = try tree2.createNode(null, .{ .id = "r", .kind = .panel });
    for (0..400) |_| _ = try tree2.createNode(root, .{ .id = "", .kind = .button });
    var visited: usize = 0;
    var last: ?usize = null;
    while (visited < 400) : (visited += 1) last = tree2.focusNext(false);
    try testing.expectEqual(@as(?usize, 400), last); // 400th button is node index 400 (root is 0)
    try testing.expectEqual(@as(?usize, 1), tree2.focusNext(false)); // wraps
}

test "official.ui.core provides single canonical UiTree shared with UiRuntime" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(ui_core.module());
    try app.initialize();

    const tree = ui_core.treeOf(&app).?;
    const rt = app.resources.get(ui_core.runtime.UiRuntime).?;
    try testing.expectEqual(&rt.tree, tree);

    const svc_tree = try app.services.getService("engine.ui.tree", 1);
    try testing.expectEqual(@intFromPtr(tree), @intFromPtr(svc_tree.api_ptr));
}

test "UiTree.clear invokes destroy_hook for every alive node" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const Counter = struct {
        destroyed: usize = 0,
        fn onDestroy(ctx: ?*anyopaque, _: ui_core.UiNodeId) void {
            const c: *@This() = @ptrCast(@alignCast(ctx.?));
            c.destroyed += 1;
        }
    };
    var counter = Counter{};
    tree.hook_ctx = &counter;
    tree.destroy_hook = Counter.onDestroy;

    const root = try tree.createNode(null, .{ .id = "r", .kind = .panel });
    _ = try tree.createNode(root, .{ .id = "a", .kind = .label, .text = "A" });
    _ = try tree.createNode(root, .{ .id = "b", .kind = .button, .text = "B" });

    tree.clear();
    try testing.expectEqual(@as(usize, 3), counter.destroyed);
    try testing.expectEqual(@as(usize, 0), tree.nodeCount());
}

test "UiTree portal hitTest respects ancestor visibility, pointer_events, and transforms" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const root = try tree.createNode(null, .{
        .id = "root",
        .kind = .panel,
        .style = .{ .width = 200, .height = 200, .transform = .{ .translate_x = 40, .translate_y = 20 } },
    });
    const portal = try tree.createNode(root, .{
        .id = "portal",
        .kind = .button,
        .style = .{ .is_portal = true, .width = 50, .height = 30 },
    });
    tree.layoutTree(400, 300);

    // Portal is translated by ancestor (+40, +20), so hit at (10, 10) misses and (50, 30) hits.
    try testing.expect(tree.hitTest(10, 10) == null);
    try testing.expectEqual(@as(?usize, portal), tree.hitTest(50, 30));

    // Ancestor pointer_events = .none blocks portal hit-testing.
    tree.nodes.items[root].style.pointer_events = .none;
    try testing.expect(tree.hitTest(50, 30) == null);
    tree.nodes.items[root].style.pointer_events = .auto;

    // Ancestor visible = false blocks portal hit-testing.
    tree.nodes.items[root].style.visible = false;
    try testing.expect(tree.hitTest(50, 30) == null);
}

test "UiTree ui_scale divides layout viewport and scales paint primitives" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();
    tree.setScale(2.0);

    const root = try tree.createNode(null, .{
        .id = "root",
        .kind = .panel,
        .style = .{
            .width_spec = .{ .percent = 100 },
            .height = 100,
            .corner_radii = .{ 4, 4, 4, 4 },
            .border_widths = .{ 1, 1, 1, 1 },
            .shadow = .{ .offset_x = 2, .offset_y = 3, .spread = 1, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.5 } },
        },
    });
    tree.layoutTree(800, 600);
    // 100% of 800 / 2.0 = 400 logical width.
    try testing.expectApproxEqAbs(@as(f32, 400.0), tree.nodes.items[root].layout.width, 0.01);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(testing.allocator);
    try tree.paint(testing.allocator, &cmds);

    // Shadow and rounded_rect should have scaled offsets, radii, and border widths.
    try testing.expect(cmds.items.len >= 2);
    const sh = cmds.items[0].rounded_rect;
    try testing.expectApproxEqAbs(@as(f32, 2.0), sh.x, 0.01); // 0 + 2*2 - 1*2
    try testing.expectApproxEqAbs(@as(f32, 4.0), sh.y, 0.01); // 0 + 3*2 - 1*2
    try testing.expectApproxEqAbs(@as(f32, 8.0), sh.corner_radii[0], 0.01);

    const rr = cmds.items[1].rounded_rect;
    try testing.expectApproxEqAbs(@as(f32, 800.0), rr.width, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 2.0), rr.border_widths[0], 0.01);
    try testing.expectApproxEqAbs(@as(f32, 8.0), rr.corner_radii[0], 0.01);
}

test "FontRegistry.scaleForFontId and font-aware TextMeasureFontFn" {
    var reg = ui_core.fonts.FontRegistry.init(testing.allocator);
    defer reg.deinit();

    const fh = try reg.register(.{ .name = "Big", .base_px = 32.0 });
    const fid = reg.fontIdFor(fh);
    try testing.expectEqual(@as(u64, 1), fid);
    try testing.expectApproxEqAbs(@as(f32, 0.5), reg.scaleForFontId(fid, 16.0), 0.001);

    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();
    tree.setFontRegistry(&reg);

    const FontCapture = struct {
        last_font_id: u64 = 999,
        fn measure(ctx: ?*anyopaque, font_id: u64, content: []const u8, scale: f32) f32 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.last_font_id = font_id;
            return @as(f32, @floatFromInt(content.len)) * 10.0 * scale;
        }
    };
    var cap = FontCapture{};
    tree.measure_text_ctx = &cap;
    tree.measure_text_with_font_fn = FontCapture.measure;

    const row = try tree.createNode(null, .{ .id = "row", .kind = .panel, .style = .{ .direction = .row, .width = 400, .height = 100 } });
    const lbl = try tree.createNode(row, .{
        .id = "lbl",
        .kind = .label,
        .text = "Hello",
        .style = .{ .font_id = fid, .font_size_px = 16.0, .padding = 0 },
    });
    tree.layoutTree(400, 300);

    try testing.expectEqual(fid, cap.last_font_id);
    // 5 chars * 10.0 * (16/32 = 0.5) = 25.0
    try testing.expectApproxEqAbs(@as(f32, 25.0), tree.nodes.items[lbl].layout.width, 0.01);

    cap.last_font_id = 999;
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(testing.allocator);
    try tree.paint(testing.allocator, &cmds);
    try testing.expectEqual(fid, cap.last_font_id);
}

test "UiTree nested portals under reallocation do not dangle" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel, .style = .{ .width = 400, .height = 400 } });
    // Create enough top-level and nested portals to force ArrayList reallocations during paint.
    for (0..24) |i| {
        const p1 = try tree.createNode(root, .{
            .id = "",
            .kind = .panel,
            .style = .{ .is_portal = true, .width = 20, .height = 20, .bg_color = .{ .r = 1, .g = 0, .b = 0, .a = 1 } },
        });
        _ = try tree.createNode(p1, .{
            .id = "",
            .kind = .panel,
            .style = .{
                .is_portal = true,
                .width = 10,
                .height = 10,
                .bg_color = .{ .r = 0, .g = 1, .b = @as(f32, @floatFromInt(i)) / 24.0, .a = 1 },
            },
        });
    }
    tree.layoutTree(400, 400);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(testing.allocator);
    try tree.paint(testing.allocator, &cmds);

    // 1 root + 24 outer portals + 24 nested portals = 49 rects
    try testing.expectEqual(@as(usize, 49), cmds.items.len);
}

test "UiTree portal below modal ordering in paint and hitTest" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const base_root = try tree.createNode(null, .{
        .id = "base_root",
        .kind = .panel,
        .style = .{ .layer = .base, .width = 300, .height = 300, .bg_color = .{ .r = 0.1, .g = 0.1, .b = 0.1, .a = 1 } },
    });
    _ = try tree.createNode(base_root, .{
        .id = "overlay_portal",
        .kind = .button,
        .style = .{
            .is_portal = true,
            .layer = .overlay,
            .width = 100,
            .height = 100,
            .bg_color = .{ .r = 0.2, .g = 0.8, .b = 0.2, .a = 1 },
        },
    });
    const modal_root = try tree.createNode(null, .{
        .id = "modal_root",
        .kind = .panel,
        .style = .{ .layer = .modal, .width = 200, .height = 200, .bg_color = .{ .r = 0.8, .g = 0.2, .b = 0.2, .a = 1 } },
    });
    tree.layoutTree(400, 400);

    // hitTest at (50, 50) must hit modal_root, never overlay_portal.
    try testing.expectEqual(@as(?usize, modal_root), tree.hitTest(50, 50));

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(testing.allocator);
    try tree.paint(testing.allocator, &cmds);

    var portal_cmd: ?usize = null;
    var modal_cmd: ?usize = null;
    for (cmds.items, 0..) |cmd, idx| {
        if (cmd != .rect) continue;
        if (@abs(cmd.rect.color.g - 0.8) < 1e-4) portal_cmd = idx;
        if (@abs(cmd.rect.color.r - 0.8) < 1e-4) modal_cmd = idx;
    }
    try testing.expect(portal_cmd != null and modal_cmd != null);
    try testing.expect(portal_cmd.? < modal_cmd.?);
}

test "UiTree parent-pivot child positioning and screenToLocal" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const parent = try tree.createNode(null, .{
        .id = "parent",
        .kind = .panel,
        .style = .{
            .width = 100,
            .height = 100,
            .padding = 0,
            .transform = .{ .scale_x = 2.0, .scale_y = 2.0 },
            .bg_color = .{ .r = 0.2, .g = 0.2, .b = 0.2, .a = 1 },
        },
    });
    const child = try tree.createNode(parent, .{
        .id = "child",
        .kind = .panel,
        .style = .{
            .position = .absolute,
            .left = 10,
            .top = 10,
            .width = 20,
            .height = 30,
            .padding = 0,
            .bg_color = .{ .r = 0.9, .g = 0.1, .b = 0.1, .a = 1 },
        },
    });
    tree.layoutTree(400, 400);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(testing.allocator);
    try tree.paint(testing.allocator, &cmds);

    // Parent (0,0,100,100) scaled 2x around center (50,50) -> (-50,-50,200,200).
    // Child (10,10,20,30) scaled 2x around parent center (50,50) -> (-30,-30,40,60).
    try testing.expectApproxEqAbs(@as(f32, -30.0), cmds.items[1].rect.x, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -30.0), cmds.items[1].rect.y, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 40.0), cmds.items[1].rect.width, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 60.0), cmds.items[1].rect.height, 1e-3);

    const local_tl = tree.screenToLocal(child, -30.0, -30.0);
    try testing.expectApproxEqAbs(@as(f32, 0.0), local_tl.x, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.0), local_tl.y, 1e-3);

    const local_br = tree.screenToLocal(child, 10.0, 30.0);
    try testing.expectApproxEqAbs(@as(f32, 20.0), local_br.x, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 30.0), local_br.y, 1e-3);
}

test "UiTree wrapTextForNode uses resolved font_id" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const Measure = struct {
        fn call(_: ?*anyopaque, font_id: u64, txt: []const u8, scale: f32) f32 {
            const per_char: f32 = if (font_id == 42) 20.0 else 5.0;
            return @as(f32, @floatFromInt(txt.len)) * per_char * scale;
        }
    };
    tree.measure_text_with_font_fn = Measure.call;

    var lines_default: std.ArrayList([]const u8) = .empty;
    defer lines_default.deinit(testing.allocator);
    try tree.wrapText(testing.allocator, "hello world", 100.0, 1.0, &lines_default);
    // 11 chars * 5.0 = 55.0 <= 100.0 -> 1 line
    try testing.expectEqual(@as(usize, 1), lines_default.items.len);

    var lines_font42: std.ArrayList([]const u8) = .empty;
    defer lines_font42.deinit(testing.allocator);
    try tree.wrapTextForNode(.{ .font_id = 42 }, testing.allocator, "hello world", 100.0, 1.0, &lines_font42);
    // "hello" = 5 * 20 = 100, "hello world" = 220 > 100 -> 2 lines
    try testing.expectEqual(@as(usize, 2), lines_font42.items.len);
}

test "UiTree inline preedit composes display run, displaces suffix, paints underline/highlight, and maps caret" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const tb = try tree.createNode(null, .{
        .id = "tb",
        .kind = .textbox,
        .text = "hello world",
        .placeholder = "type here",
        .style = .{ .position = .absolute, .left = 10, .top = 20, .width = 260, .height = 32, .padding = 4, .font_scale = 1.0 },
    });
    tree.layoutTree(400, 300);
    tree.setFocus(tb, true);
    tree.text_cursor = 6; // after "hello "

    const before_caret = tree.focusedCaretRect().?;
    tree.setPreedit("日本", 0, 1);

    // Committed text must remain untouched during preedit.
    try testing.expectEqualStrings("hello world", tree.nodes.items[tb].text);
    try testing.expectEqualStrings("日本", tree.activePreedit());

    const preedit_caret = tree.focusedCaretRect().?;
    // Caret moves by 1 codepoint ("日", 4.4px at scale 1.0) past "hello ".
    try testing.expectApproxEqAbs(before_caret.x + 4.4, preedit_caret.x, 0.01);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(alloc);
    try tree.paint(alloc, &cmds);

    var text_count: usize = 0;
    var text_cmd_idx: ?usize = null;
    var clip_push_idx: ?usize = null;
    var clip_pop_idx: ?usize = null;
    var saw_highlight = false;
    var highlight_idx: ?usize = null;
    var saw_underline = false;
    var underline_idx: ?usize = null;
    var caret_rect: ?ui_core.Rect = null;
    var caret_idx: ?usize = null;

    for (cmds.items, 0..) |cmd, i| {
        switch (cmd) {
            .clip_push => if (clip_push_idx == null) {
                clip_push_idx = i;
            },
            .clip_pop => clip_pop_idx = i,
            .text => |t| {
                text_count += 1;
                text_cmd_idx = i;
                // Single composed display run: prefix + preedit + displaced suffix.
                try testing.expectEqualStrings("hello 日本world", t.content);
            },
            .rect => |r| {
                if (@abs(r.width - 1.5) < 0.01 and @abs(r.height - 8.0) < 0.01) {
                    caret_rect = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height };
                    caret_idx = i;
                } else if (@abs(r.height - 1.0) < 0.01 and @abs(r.width - 8.8) < 0.02) {
                    // 2 codepoints ("日本") * 4.4px = 8.8px underline at x = 10 + 4 + 6*4.4 = 40.4.
                    try testing.expectApproxEqAbs(@as(f32, 40.4), r.x, 0.02);
                    saw_underline = true;
                    underline_idx = i;
                } else if (@abs(r.height - 8.0) < 0.01 and @abs(r.width - 4.4) < 0.02 and r.color.b > 0.9) {
                    // 1 selected codepoint ("日") * 4.4px = 4.4px highlight at x = 40.4.
                    try testing.expectApproxEqAbs(@as(f32, 40.4), r.x, 0.02);
                    saw_highlight = true;
                    highlight_idx = i;
                }
            },
            else => {},
        }
    }

    try testing.expectEqual(@as(usize, 1), text_count);
    try testing.expect(saw_highlight and saw_underline and caret_rect != null);
    try testing.expect(clip_push_idx.? < highlight_idx.?);
    try testing.expect(highlight_idx.? < text_cmd_idx.?);
    try testing.expect(text_cmd_idx.? < underline_idx.?);
    try testing.expect(underline_idx.? < caret_idx.?);
    try testing.expect(caret_idx.? < clip_pop_idx.?);
    try testing.expectApproxEqAbs(preedit_caret.x, caret_rect.?.x, 0.01);
    try testing.expectApproxEqAbs(preedit_caret.y, caret_rect.?.y, 0.01);

    // Invalid UTF-8 clears preedit; empty textbox suppresses placeholder during preedit.
    try tree.setNodeText(tb, "");
    tree.setPreedit("x", -1, -1);
    cmds.clearRetainingCapacity();
    try tree.paint(alloc, &cmds);
    var saw_placeholder = false;
    var saw_preedit_only = false;
    for (cmds.items) |cmd| {
        if (cmd == .text) {
            if (std.mem.eql(u8, cmd.text.content, "type here")) saw_placeholder = true;
            if (std.mem.eql(u8, cmd.text.content, "x")) saw_preedit_only = true;
        }
    }
    try testing.expect(!saw_placeholder);
    try testing.expect(saw_preedit_only);

    tree.setPreedit("\xff\xfe", 0, 1);
    try testing.expectEqualStrings("", tree.activePreedit());
    cmds.clearRetainingCapacity();
    try tree.paint(alloc, &cmds);
    for (cmds.items) |cmd| {
        if (cmd == .text and std.mem.eql(u8, cmd.text.content, "type here")) saw_placeholder = true;
    }
    try testing.expect(saw_placeholder);
}

test "UiTree inline preedit masks password fields and never exposes plaintext" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    const pw = try tree.createNode(null, .{
        .id = "pw",
        .kind = .textbox,
        .text = "pw",
        .mask_char = '*',
        .style = .{ .position = .absolute, .left = 0, .top = 0, .width = 200, .height = 30, .padding = 4, .font_scale = 1.0 },
    });
    tree.layoutTree(400, 300);
    tree.setFocus(pw, true);
    tree.text_cursor = 1; // "p" | "w"
    tree.setPreedit("日本a", 1, 1); // 3 codepoints -> 1 + 3 + 1 = 5 masked chars

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(alloc);
    try tree.paint(alloc, &cmds);

    var saw_masked = false;
    var saw_underline = false;
    var saw_highlight = false;
    var painted_caret_x: ?f32 = null;
    for (cmds.items) |cmd| {
        switch (cmd) {
            .text => |t| {
                try testing.expect(std.mem.indexOf(u8, t.content, "日本") == null);
                try testing.expect(std.mem.indexOf(u8, t.content, "pw") == null);
                try testing.expectEqualStrings("*****", t.content);
                saw_masked = true;
            },
            .rect => |r| {
                if (@abs(r.height - 1.0) < 0.01 and @abs(r.width - 13.2) < 0.02) {
                    // 3 preedit codepoints * 4.4px = 13.2px starting after 1 prefix char (4 + 4.4 = 8.4).
                    try testing.expectApproxEqAbs(@as(f32, 8.4), r.x, 0.02);
                    saw_underline = true;
                } else if (@abs(r.height - 8.0) < 0.01 and @abs(r.width - 4.4) < 0.02 and r.color.b > 0.9) {
                    // 1 selected codepoint at offset 1+1=2 chars -> x = 4 + 8.8 = 12.8.
                    try testing.expectApproxEqAbs(@as(f32, 12.8), r.x, 0.02);
                    saw_highlight = true;
                } else if (@abs(r.width - 1.5) < 0.01 and @abs(r.height - 8.0) < 0.01) {
                    painted_caret_x = r.x;
                }
            },
            else => {},
        }
    }

    const caret_rect = tree.focusedCaretRect().?;
    try testing.expect(saw_masked and saw_underline and saw_highlight and painted_caret_x != null);
    // Caret after prefix(1) + sel_start(1) + sel_len(1) = 3 chars -> x = 4 + 13.2 = 17.2.
    try testing.expectApproxEqAbs(@as(f32, 17.2), caret_rect.x, 0.02);
    try testing.expectApproxEqAbs(caret_rect.x, painted_caret_x.?, 0.02);
}

test "UiTree inline preedit respects alignment, multiline layout, and focus/commit clearing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();

    // Right-aligned single-line textbox.
    const aligned = try tree.createNode(null, .{
        .id = "aligned",
        .kind = .textbox,
        .text = "ab",
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 0,
            .width = 108, // inner_w = 100 with padding=4
            .height = 30,
            .padding = 4,
            .font_scale = 1.0,
            .text_align = .right,
        },
    });
    // Multiline textbox.
    const multi = try tree.createNode(null, .{
        .id = "multi",
        .kind = .textbox,
        .text = "line0\nabcd\nline2",
        .style = .{
            .position = .absolute,
            .left = 0,
            .top = 40,
            .width = 160,
            .height = 48,
            .padding = 4,
            .font_scale = 1.0,
        },
    });
    tree.layoutTree(400, 300);

    // Test right alignment: "a" + "XY" + "b" = 4 chars = 17.6px -> line_x = 4 + (100 - 17.6) = 86.4.
    tree.setFocus(aligned, true);
    tree.text_cursor = 1;
    tree.setPreedit("XY", 2, 0);

    const aligned_caret = tree.focusedCaretRect().?;
    // Caret after "aXY" (3 chars = 13.2px) from line_x=86.4 -> x = 99.6.
    try testing.expectApproxEqAbs(@as(f32, 99.6), aligned_caret.x, 0.02);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(alloc);
    try tree.paint(alloc, &cmds);
    var aligned_underline_x: ?f32 = null;
    var aligned_painted_caret_x: ?f32 = null;
    for (cmds.items) |cmd| {
        if (cmd == .rect) {
            if (@abs(cmd.rect.height - 1.0) < 0.01 and @abs(cmd.rect.width - 8.8) < 0.02) {
                aligned_underline_x = cmd.rect.x;
            } else if (@abs(cmd.rect.width - 1.5) < 0.01 and @abs(cmd.rect.height - 8.0) < 0.01) {
                aligned_painted_caret_x = cmd.rect.x;
            }
        }
    }
    // Underline for "XY" starts after "a" (4.4px) from line_x=86.4 -> x = 90.8.
    try testing.expectApproxEqAbs(@as(f32, 90.8), aligned_underline_x.?, 0.02);
    try testing.expectApproxEqAbs(aligned_caret.x, aligned_painted_caret_x.?, 0.02);

    // Switching focus clears old preedit.
    tree.setFocus(multi, true);
    try testing.expectEqualStrings("", tree.activePreedit());

    // Multiline preedit on line 1 between "ab" and "cd".
    tree.text_cursor = 8; // "line0\nab" | "cd\nline2"
    tree.setPreedit("XY", -1, -1);
    const multi_caret = tree.focusedCaretRect().?;

    cmds.clearRetainingCapacity();
    try tree.paint(alloc, &cmds);
    var saw_multiline_composed = false;
    var multi_underline: ?ui_core.Rect = null;
    var multi_painted_caret: ?ui_core.Rect = null;
    for (cmds.items) |cmd| {
        switch (cmd) {
            .text => |t| {
                if (std.mem.eql(u8, t.content, "line0\nabXYcd\nline2")) saw_multiline_composed = true;
            },
            .rect => |r| {
                if (@abs(r.height - 1.0) < 0.01 and @abs(r.width - 8.8) < 0.02) {
                    multi_underline = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height };
                } else if (@abs(r.width - 1.5) < 0.01 and @abs(r.height - 8.0) < 0.01) {
                    multi_painted_caret = .{ .x = r.x, .y = r.y, .width = r.width, .height = r.height };
                }
            },
            else => {},
        }
    }
    try testing.expect(saw_multiline_composed);
    try testing.expect(multi_underline != null and multi_painted_caret != null);
    try testing.expectApproxEqAbs(multi_caret.x, multi_painted_caret.?.x, 0.02);
    try testing.expectApproxEqAbs(multi_caret.y, multi_painted_caret.?.y, 0.02);
    // Underline is on line 1 (y = caret.y + 8.0) starting after "ab" (4 + 8.8 = 12.8).
    try testing.expectApproxEqAbs(@as(f32, 12.8), multi_underline.?.x, 0.02);
    try testing.expectApproxEqAbs(multi_caret.y + 8.0, multi_underline.?.y, 0.02);

    // Committing text clears preedit.
    try testing.expect(try tree.handleTextInput("Z"));
    try testing.expectEqualStrings("", tree.activePreedit());
    try testing.expectEqualStrings("line0\nabZcd\nline2", tree.nodes.items[multi].text);
}

test "auto-width row child with a min width wider than its container lays out without asserting" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();
    const row = try tree.createNode(null, .{ .id = "row", .kind = .panel, .style = .{ .direction = .row, .width = 100 } });
    const label = try tree.createNode(row, .{ .id = "wide", .kind = .label, .text = "Hi", .style = .{ .min_width = 150 } });
    tree.layoutTree(800, 600);
    try testing.expect(tree.nodes.items[label].layout.width >= 150);
}

test "textbox caret and deletion move by grapheme" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();
    const tb = try tree.createNode(null, .{ .id = "t", .kind = .textbox });
    tree.focused_node = tb;
    try tree.setNodeText(tb, "e\u{0301}x");
    tree.text_cursor = tree.nodes.items[tb].text.len;
    tree.moveTextCursor(-1);
    try testing.expectEqual(@as(usize, "e\u{0301}".len), tree.text_cursor);
    try testing.expect(try tree.handleBackspace());
    try testing.expectEqualStrings("x", tree.nodes.items[tb].text);
}

fn isGraphemeBoundary(value: []const u8, pos: usize) bool {
    if (pos > value.len) return false;
    var cursor: usize = 0;
    while (cursor < pos) {
        const next = ui_core.UiTree.graphemeNext(value, cursor);
        if (next <= cursor) return false;
        cursor = next;
    }
    return cursor == pos;
}

test "textbox clicks and vertical caret movement land on grapheme boundaries" {
    var tree = ui_core.UiTree.init(testing.allocator);
    defer tree.deinit();
    const tb = try tree.createNode(null, .{
        .id = "t",
        .kind = .textbox,
        .text = "e\u{0301}x\nabc",
        .style = .{ .width = 160, .height = 48 },
    });
    tree.layoutTree(400, 300);
    tree.focused_node = tb;
    const rect = tree.nodes.items[tb].layout;
    const sample = tree.nodes.items[tb].text;
    var x = rect.x;
    while (x <= rect.x + rect.width) : (x += 1) {
        const at = tree.textOffsetAt(tb, x, rect.y + 4);
        try testing.expect(isGraphemeBoundary(sample, at));
        try testing.expect(at != 1);
    }
    const inside = tree.textOffsetAt(tb, rect.x + 6, rect.y + 4);
    try testing.expect(inside == 0 or inside == "e\u{0301}".len or inside == "e\u{0301}x".len);

    tree.text_cursor = "e\u{0301}".len;
    tree.moveTextCursorVertical(1);
    try testing.expect(isGraphemeBoundary(sample, tree.text_cursor));
    try testing.expect(tree.text_cursor >= "e\u{0301}x\n".len);

    tree.text_cursor = 1;
    tree.moveTextCursorVertical(1);
    try testing.expect(isGraphemeBoundary(sample, tree.text_cursor));
    try testing.expect(tree.text_cursor != 1);
    tree.setTextCursor(1, false);
    try testing.expect(tree.text_cursor != 1);
    try testing.expect(isGraphemeBoundary(sample, tree.text_cursor));
}

test "semantic snapshot uses the same text layout clusters as selection" {
    var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
    defer rt.deinit();
    const label = try rt.tree.createNode(null, .{
        .id = "title",
        .kind = .label,
        .text = "e\u{0301}x",
        .style = .{ .width = 80, .height = 24 },
    });
    _ = label;
    var snapshot: std.ArrayList(ui_core.accessibility.SemanticNode) = .empty;
    defer snapshot.deinit(testing.allocator);
    try ui_core.accessibility.buildSemanticSnapshot(testing.allocator, &rt.tree, &snapshot);
    try testing.expectEqual(@as(usize, 1), snapshot.items.len);
    var layout = try text.layoutText(testing.allocator, "e\u{0301}x", 1);
    defer layout.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, @intCast(layout.clusters.len)), snapshot.items[0].cluster_count);
    try testing.expectEqual(@as(u32, @intCast(layout.cursorAt(layout.size.width, 0))), snapshot.items[0].caret);
    try testing.expect(layout.clusters.len < "e\u{0301}x".len);
    try testing.expectEqualStrings("e\u{0301}x", snapshot.items[0].label);
}
