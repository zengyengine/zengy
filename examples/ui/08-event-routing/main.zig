//! Example 08: Capture -> target -> bubble event routing and stopPropagation via EventRouter.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const root = try ctx.addPanel(null, "root", .{ .width = 300, .height = 200 });
    const btn = try ctx.addButton(root, "action_btn", "Trigger", "trigger", .{ .width = 120, .height = 40 });
    const root_id = ctx.rt.tree.idOf(root).?;
    const btn_id = ctx.rt.tree.idOf(btn).?;

    const Trace = struct {
        buf: [4]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), ch: u8) void {
            if (self.len < self.buf.len) {
                self.buf[self.len] = ch;
                self.len += 1;
            }
        }
    };
    var trace = Trace{};

    const H = struct {
        fn onCap(c: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            const t: *Trace = @ptrCast(@alignCast(c.?));
            t.push('C');
        }
        fn onTarget(c: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            const t: *Trace = @ptrCast(@alignCast(c.?));
            t.push('T');
        }
        fn onBubble(c: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            const t: *Trace = @ptrCast(@alignCast(c.?));
            t.push('B');
            ev.stopPropagation();
        }
    };

    try ctx.rt.events.on(root_id, .click, true, H.onCap, &trace);
    try ctx.rt.events.on(btn_id, .click, false, H.onTarget, &trace);
    try ctx.rt.events.on(root_id, .click, false, H.onBubble, &trace);

    ctx.step(1.0 / 60.0);
    const r = ctx.rt.tree.nodes.items[btn].layout;
    _ = try ctx.stepInput(.{ .mouse_x = r.x + 10, .mouse_y = r.y + 10, .left_down = true, .left_clicked = true }, 1.0 / 60.0);
    _ = try ctx.stepInput(.{ .mouse_x = r.x + 10, .mouse_y = r.y + 10, .left_released = true }, 1.0 / 60.0);
    try std.testing.expectEqualStrings("CTB", trace.buf[0..trace.len]);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
