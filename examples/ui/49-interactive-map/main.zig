//! Example 49: Interactive pan/zoom map viewport rendered via UiCanvas and BehaviorHost.
const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

const MapState = struct {
    pan_x: f32 = 0,
    pan_y: f32 = 0,
    zoom: f32 = 1.0,
    pub fn init() @This() {
        return .{};
    }
};

const map_desc = ui_core.behavior.BehaviorDescriptor(MapState){
    .event = struct {
        fn call(st: *MapState, _: *ui_core.UiTree, _: ui_core.UiNodeId, ev_ptr: *const anyopaque) bool {
            const ev: *const ui_core.event_router.UiEvent = @ptrCast(@alignCast(ev_ptr));
            if (ev.kind == .wheel) {
                st.zoom = std.math.clamp(st.zoom + ev.wheel_dy * 0.1, 0.5, 4.0);
                return true;
            }
            return false;
        }
    }.call,
    .paint = struct {
        fn call(st: *const MapState, _: *const ui_core.UiTree, _: ui_core.UiNodeId, rect: ui_core.UiRect, out: *std.ArrayList(graphics.DrawCommand), alloc: std.mem.Allocator) !void {
            var cv = ui_core.canvas.UiCanvas.init(alloc, out);
            try cv.save();
            try cv.pushClip(rect.x, rect.y, rect.width, rect.height);
            cv.translate(rect.x + rect.width * 0.5 + st.pan_x, rect.y + rect.height * 0.5 + st.pan_y);
            cv.scale(st.zoom, st.zoom);
            try cv.drawCircle(0, 0, 12, 16, .{ .r = 0.3, .g = 0.8, .b = 0.9, .a = 1.0 });
            try cv.drawLine(-80, 0, 80, 0, 1.5, .{ .r = 0.4, .g = 0.5, .b = 0.6, .a = 0.8 });
            try cv.restore();
        }
    }.call,
};

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const map = try ctx.rt.tree.createNode(null, .{ .id = "map_canvas", .kind = .custom, .style = .{ .width = 400, .height = 300 } });
    const mid = ctx.rt.tree.idOf(map).?;
    _ = try ctx.rt.behaviors.attach(MapState, mid, map_desc, .{});

    ctx.step(1.0 / 60.0);
    _ = try ctx.stepInput(.{ .mouse_x = 120, .mouse_y = 120, .wheel_dy = 2.0 }, 1.0 / 60.0);
    try std.testing.expect(ctx.rt.behaviors.getState(MapState, mid).?.zoom > 1.0);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
