//! Example 52: Cozy interactive HUD combining inventory, currency/stamina stats, transitions, and dialog toasts.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

const CozyState = struct {
    gold: i32 = 120,
    stamina: i32 = 55,
    potions: u32 = 2,
    hud_lbl_idx: usize,
    potion_btn_idx: usize,
    card_idx: usize,
    rt: *ui_core.runtime.UiRuntime,

    fn syncHud(self: *CozyState) void {
        var buf: [64]u8 = undefined;
        const hud = std.fmt.bufPrint(&buf, "Gold: {d}g  |  Stamina: {d}/100", .{ self.gold, self.stamina }) catch return;
        self.rt.tree.setText(self.hud_lbl_idx, hud) catch {};

        var pbuf: [32]u8 = undefined;
        const ptxt = std.fmt.bufPrint(&pbuf, "Drink Berry Tea (x{d})", .{self.potions}) catch return;
        self.rt.tree.setText(self.potion_btn_idx, ptxt) catch {};
    }

    fn onPotionClick(user_data: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
        if (ev.phase != .target) return;
        const self: *CozyState = @ptrCast(@alignCast(user_data orelse return));
        if (self.potions > 0) {
            self.potions -= 1;
            self.stamina = @min(100, self.stamina + 30);
            self.syncHud();
            _ = self.rt.toasts.push("Warm Berry Tea restored +30 stamina!", 2.5, 0) catch {};
            if (self.rt.tree.idOf(self.card_idx)) |cid| {
                self.rt.transitions.start(.{
                    .node = cid,
                    .duration_s = 0.25,
                    .easing = .ease_out_cubic,
                    .from_scale = 1.0,
                    .to_scale = 1.04,
                    .ping_pong = true,
                    .repeat_count = 1,
                }) catch {};
            }
        }
    }

    fn onBuyClick(user_data: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
        if (ev.phase != .target) return;
        const self: *CozyState = @ptrCast(@alignCast(user_data orelse return));
        if (self.gold >= 35) {
            self.gold -= 35;
            self.potions += 1;
            self.syncHud();
            _ = self.rt.toasts.push("Bought Berry Tea (-35g)", 2.0, 0) catch {};
        }
    }
};

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const card = try ctx.addPanel(null, "cozy_card", .{
        .width = 360,
        .height = 240,
        .padding = 18,
        .gap = 12,
        .bg_color = .{ .r = 0.16, .g = 0.15, .b = 0.20, .a = 1.0 },
        .corner_radii = .{ 16, 16, 16, 16 },
        .shadow = .{ .offset_x = 0, .offset_y = 6, .spread = 4, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.35 } },
    });
    _ = try ctx.addLabel(card, "greeting", "Lantern Camp", .{ .height = 28 });
    const hud_lbl = try ctx.addLabel(card, "hud_stats", "Gold: 120g  |  Stamina: 55/100", .{ .height = 24 });
    const potion_btn = try ctx.addButton(card, "potion_btn", "Drink Berry Tea (x2)", "drink_tea", .{
        .height = 42,
        .corner_radii = .{ 12, 12, 12, 12 },
        .bg_color = .{ .r = 0.38, .g = 0.62, .b = 0.56, .a = 1.0 },
    });
    const buy_btn = try ctx.addButton(card, "buy_btn", "Buy Berry Tea (35g)", "buy_tea", .{
        .height = 42,
        .corner_radii = .{ 12, 12, 12, 12 },
        .bg_color = .{ .r = 0.48, .g = 0.42, .b = 0.64, .a = 1.0 },
    });

    var state: CozyState = .{
        .hud_lbl_idx = hud_lbl,
        .potion_btn_idx = potion_btn,
        .card_idx = card,
        .rt = &ctx.rt,
    };

    try ctx.rt.events.on(ctx.rt.tree.idOf(potion_btn).?, .click, false, CozyState.onPotionClick, &state);
    try ctx.rt.events.on(ctx.rt.tree.idOf(buy_btn).?, .click, false, CozyState.onBuyClick, &state);

    // Fade-in transition on entry.
    try ctx.rt.transitions.start(.{
        .node = ctx.rt.tree.idOf(card).?,
        .duration_s = 0.3,
        .easing = .ease_out_cubic,
        .from_alpha = 0.0,
        .to_alpha = 1.0,
    });
    ctx.step(0.3);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), ctx.rt.tree.nodes.items[card].style.opacity, 1e-3);

    // Click "Drink Berry Tea" button -> stamina 55 -> 85, potions 2 -> 1, dialog toast pushed.
    const pb_layout = ctx.rt.tree.nodes.items[potion_btn].layout;
    const px = pb_layout.x + pb_layout.width * 0.5;
    const py = pb_layout.y + pb_layout.height * 0.5;
    _ = try ctx.stepInput(.{ .mouse_x = px, .mouse_y = py, .left_down = true, .left_clicked = true }, 0.016);
    _ = try ctx.stepInput(.{ .mouse_x = px, .mouse_y = py, .left_down = false, .left_released = true }, 0.016);
    try std.testing.expectEqual(@as(i32, 85), state.stamina);
    try std.testing.expectEqual(@as(u32, 1), state.potions);
    try std.testing.expect(ctx.rt.toasts.items.items.len >= 1);

    // Click "Buy Berry Tea" button -> gold 120 -> 85, potions 1 -> 2.
    const bb_layout = ctx.rt.tree.nodes.items[buy_btn].layout;
    const bx = bb_layout.x + bb_layout.width * 0.5;
    const by = bb_layout.y + bb_layout.height * 0.5;
    _ = try ctx.stepInput(.{ .mouse_x = bx, .mouse_y = by, .left_down = true, .left_clicked = true }, 0.016);
    _ = try ctx.stepInput(.{ .mouse_x = bx, .mouse_y = by, .left_down = false, .left_released = true }, 0.016);
    try std.testing.expectEqual(@as(i32, 85), state.gold);
    try std.testing.expectEqual(@as(u32, 2), state.potions);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
