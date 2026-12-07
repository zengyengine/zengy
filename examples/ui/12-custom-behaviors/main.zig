//! Example 12: Custom behaviors via BehaviorHost (attach, update, on_event, paint, detach).
const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

const MeterState = struct {
    level: f32,
    clicks: u32 = 0,
    pub fn init(initial: f32) @This() {
        return .{ .level = initial };
    }
};

const meter_desc = ui_core.behavior.BehaviorDescriptor(MeterState){
    .update = struct {
        fn call(st: *MeterState, _: *ui_core.UiTree, _: ui_core.UiNodeId, dt: f32) void {
            st.level = @min(1.0, st.level + dt * 0.5);
        }
    }.call,
    .event = struct {
        fn call(st: *MeterState, _: *ui_core.UiTree, _: ui_core.UiNodeId, ev_ptr: *const anyopaque) bool {
            const ev: *const ui_core.event_router.UiEvent = @ptrCast(@alignCast(ev_ptr));
            if (ev.kind == .click) {
                st.clicks += 1;
                return true;
            }
            return false;
        }
    }.call,
    .paint = struct {
        fn call(st: *const MeterState, _: *const ui_core.UiTree, _: ui_core.UiNodeId, rect: ui_core.UiRect, out: *std.ArrayList(graphics.DrawCommand), alloc: std.mem.Allocator) !void {
            try out.append(alloc, .{ .rect = .{
                .x = rect.x + 2,
                .y = rect.y + 2,
                .width = (rect.width - 4) * st.level,
                .height = rect.height - 4,
                .color = .{ .r = 0.2, .g = 0.75, .b = 0.45, .a = 1.0 },
            } });
        }
    }.call,
};

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const node = try ctx.rt.tree.createNode(null, .{
        .id = "progress_meter",
        .kind = .custom,
        .style = .{ .width = 200, .height = 28 },
    });
    const nid = ctx.rt.tree.idOf(node).?;
    _ = try ctx.rt.behaviors.attach(MeterState, nid, meter_desc, .{@as(f32, 0.25)});

    ctx.step(0.5);
    const r = ctx.rt.tree.nodes.items[node].layout;
    _ = try ctx.stepInput(.{ .mouse_x = r.x + 10, .mouse_y = r.y + 10, .left_down = true, .left_clicked = true }, 1.0 / 60.0);
    _ = try ctx.stepInput(.{ .mouse_x = r.x + 10, .mouse_y = r.y + 10, .left_released = true }, 1.0 / 60.0);

    const st = ctx.rt.behaviors.getState(MeterState, nid).?;
    try std.testing.expect(st.level > 0.49);
    try std.testing.expectEqual(@as(u32, 1), st.clicks);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
