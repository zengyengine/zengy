//! Example 07: Custom layout via BehaviorDescriptor measure and arrange hooks.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

const StaggerLayoutState = struct {
    step_x: f32,
    row_h: f32,

    pub fn init(step_x: f32, row_h: f32) @This() {
        return .{ .step_x = step_x, .row_h = row_h };
    }
};

const stagger_desc = ui_core.behavior.BehaviorDescriptor(StaggerLayoutState){
    .measure = struct {
        fn call(state: *StaggerLayoutState, tree: *const ui_core.UiTree, node_id: ui_core.UiNodeId, avail_w: f32, avail_h: f32) ui_core.behavior.MeasureResult {
            const idx = tree.resolveId(node_id) orelse return .{ .width = avail_w, .height = avail_h };
            const count: f32 = @floatFromInt(tree.nodes.items[idx].children.items.len);
            return .{
                .width = @min(avail_w, 120.0 + count * state.step_x),
                .height = @min(avail_h, @max(state.row_h, count * state.row_h)),
            };
        }
    }.call,
    .arrange = struct {
        fn call(state: *StaggerLayoutState, tree: *ui_core.UiTree, node_id: ui_core.UiNodeId, rect: ui_core.UiRect) void {
            const idx = tree.resolveId(node_id) orelse return;
            for (tree.nodes.items[idx].children.items, 0..) |c_idx, i| {
                const fi: f32 = @floatFromInt(i);
                tree.nodes.items[c_idx].layout = .{
                    .x = rect.x + fi * state.step_x,
                    .y = rect.y + fi * state.row_h,
                    .width = 110.0,
                    .height = state.row_h - 4.0,
                };
            }
        }
    }.call,
};

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const container = try ctx.rt.tree.createNode(null, .{ .id = "stagger_box", .kind = .custom });
    const cid = ctx.rt.tree.idOf(container).?;
    _ = try ctx.rt.behaviors.attach(StaggerLayoutState, cid, stagger_desc, .{ @as(f32, 24.0), @as(f32, 34.0) });

    const c0 = try ctx.addLabel(container, "item_0", "Step 0", .{});
    const c1 = try ctx.addLabel(container, "item_1", "Step 1", .{});

    ctx.step(1.0 / 60.0);
    try std.testing.expect(ctx.rt.tree.nodes.items[c1].layout.x > ctx.rt.tree.nodes.items[c0].layout.x);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
