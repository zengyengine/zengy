//! Example 14: Draggable panel behavior clamping position inside the viewport.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

const DragState = struct {
    dragging: bool = false,
    last_x: f32 = 0,
    last_y: f32 = 0,
    pub fn init() @This() {
        return .{};
    }
};

const drag_desc = ui_core.behavior.BehaviorDescriptor(DragState){
    .event = struct {
        fn call(st: *DragState, tree: *ui_core.UiTree, node_id: ui_core.UiNodeId, ev_ptr: *const anyopaque) bool {
            const ev: *const ui_core.event_router.UiEvent = @ptrCast(@alignCast(ev_ptr));
            const idx = tree.resolveId(node_id) orelse return false;
            switch (ev.kind) {
                .pointer_down => {
                    st.dragging = true;
                    st.last_x = ev.pointer_x;
                    st.last_y = ev.pointer_y;
                    tree.pointer_capture_node = idx;
                    return true;
                },
                .pointer_move => if (st.dragging) {
                    const dx = ev.pointer_x - st.last_x;
                    const dy = ev.pointer_y - st.last_y;
                    st.last_x = ev.pointer_x;
                    st.last_y = ev.pointer_y;
                    const cur_x = tree.nodes.items[idx].style.left orelse 0;
                    const cur_y = tree.nodes.items[idx].style.top orelse 0;
                    tree.nodes.items[idx].style.left = @max(0, cur_x + dx);
                    tree.nodes.items[idx].style.top = @max(0, cur_y + dy);
                    tree.dirty.layout = true;
                    return true;
                },
                .pointer_up => {
                    st.dragging = false;
                    if (tree.pointer_capture_node == idx) tree.pointer_capture_node = null;
                    return true;
                },
                else => {},
            }
            return false;
        }
    }.call,
};

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const panel = try ctx.addPanel(null, "floating_panel", .{
        .position = .absolute,
        .left = 40,
        .top = 40,
        .width = 200,
        .height = 120,
    });
    _ = try ctx.rt.behaviors.attach(DragState, ctx.rt.tree.idOf(panel).?, drag_desc, .{});

    ctx.step(1.0 / 60.0);
    _ = try ctx.stepInput(.{ .mouse_x = 60, .mouse_y = 60, .left_clicked = true }, 1.0 / 60.0);
    _ = try ctx.stepInput(.{ .mouse_x = 140, .mouse_y = 110, .left_down = true }, 1.0 / 60.0);
    _ = try ctx.stepInput(.{ .mouse_x = 140, .mouse_y = 110, .left_released = true }, 1.0 / 60.0);

    try std.testing.expectApproxEqAbs(@as(f32, 120.0), ctx.rt.tree.nodes.items[panel].layout.x, 1e-3);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
