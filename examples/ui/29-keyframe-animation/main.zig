//! Example 29: Keyframe animation timeline driving node transform and opacity via BehaviorHost.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

const Keyframe = struct { time: f32, x: f32, scale: f32, opacity: f32 };
const KeyframeTrack = struct {
    elapsed: f32 = 0,
    keys: []const Keyframe,
    pub fn init(keys: []const Keyframe) @This() {
        return .{ .keys = keys };
    }
};

const track_desc = ui_core.behavior.BehaviorDescriptor(KeyframeTrack){
    .update = struct {
        fn call(st: *KeyframeTrack, tree: *ui_core.UiTree, node_id: ui_core.UiNodeId, dt: f32) void {
            const idx = tree.resolveId(node_id) orelse return;
            st.elapsed += dt;
            var prev = st.keys[0];
            for (st.keys[1..]) |next| {
                if (st.elapsed <= next.time) {
                    const span = @max(1e-4, next.time - prev.time);
                    const t = std.math.clamp((st.elapsed - prev.time) / span, 0.0, 1.0);
                    tree.nodes.items[idx].style.transform.translate_x = prev.x + (next.x - prev.x) * t;
                    const s = prev.scale + (next.scale - prev.scale) * t;
                    tree.nodes.items[idx].style.transform.scale_x = s;
                    tree.nodes.items[idx].style.transform.scale_y = s;
                    tree.nodes.items[idx].style.opacity = prev.opacity + (next.opacity - prev.opacity) * t;
                    tree.dirty.paint = true;
                    return;
                }
                prev = next;
            }
        }
    }.call,
};

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const keys = [_]Keyframe{
        .{ .time = 0.0, .x = 0, .scale = 0.8, .opacity = 0.2 },
        .{ .time = 0.5, .x = 80, .scale = 1.2, .opacity = 1.0 },
        .{ .time = 1.0, .x = 40, .scale = 1.0, .opacity = 0.9 },
    };
    const badge = try ctx.addPanel(null, "keyframed_badge", .{ .width = 120, .height = 48 });
    _ = try ctx.rt.behaviors.attach(KeyframeTrack, ctx.rt.tree.idOf(badge).?, track_desc, .{&keys});

    ctx.step(0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 80.0), ctx.rt.tree.nodes.items[badge].style.transform.translate_x, 1e-2);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
