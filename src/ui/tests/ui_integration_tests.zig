//! Integration and regression tests for UI runtime, event routing, bindings, drag-drop, focus, and router.

const std = @import("std");
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");

test "UiRuntime.destroySubtree and destroyNode atomically clean up all subsystems" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const UnmountTracker = struct {
        count: *usize,
        pub fn onUnmount(self: *@This(), _: std.mem.Allocator) void {
            self.count.* += 1;
        }
    };
    const BehaviorDesc = ui_core.behavior.BehaviorDescriptor(UnmountTracker){
        .unmount = UnmountTracker.onUnmount,
    };

    const NoopListener = struct {
        fn onEvent(_: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {}
        fn onBind(_: ?*anyopaque, _: []const u8, _: ui_core.binding.BindingValue) void {}
    };

    const parent = try rt.tree.createNode(null, .{ .id = "parent", .kind = .panel });
    const child = try rt.tree.createNode(parent, .{ .id = "child", .kind = .button });
    const sibling = try rt.tree.createNode(null, .{ .id = "sibling", .kind = .button });

    const parent_id = rt.tree.idOf(parent).?;
    const child_id = rt.tree.idOf(child).?;
    const sibling_id = rt.tree.idOf(sibling).?;

    var unmounted: usize = 0;
    _ = try rt.behaviors.attach(UnmountTracker, parent_id, BehaviorDesc, UnmountTracker{ .count = &unmounted });
    _ = try rt.behaviors.attach(UnmountTracker, child_id, BehaviorDesc, UnmountTracker{ .count = &unmounted });
    _ = try rt.behaviors.attach(UnmountTracker, sibling_id, BehaviorDesc, UnmountTracker{ .count = &unmounted });

    try rt.events.on(parent_id, .click, true, NoopListener.onEvent, null);
    try rt.events.on(child_id, .click, false, NoopListener.onEvent, null);
    try rt.events.on(sibling_id, .click, false, NoopListener.onEvent, null);

    try rt.bindings.subscribe("hp", parent_id, NoopListener.onBind, null);
    try rt.bindings.subscribe("hp", child_id, NoopListener.onBind, null);
    try rt.bindings.subscribe("hp", sibling_id, NoopListener.onBind, null);

    try rt.transitions.start(.{ .node = parent_id, .duration_s = 1.0, .from_alpha = 0.0, .to_alpha = 1.0 });
    try rt.transitions.start(.{ .node = child_id, .duration_s = 1.0, .from_alpha = 0.0, .to_alpha = 1.0 });
    try rt.transitions.start(.{ .node = sibling_id, .duration_s = 1.0, .from_alpha = 0.0, .to_alpha = 1.0 });

    // Destroying parent subtree must clean up parent + child, leaving sibling intact.
    rt.destroySubtree(parent);

    try std.testing.expectEqual(@as(usize, 2), unmounted);
    try std.testing.expectEqual(@as(usize, 1), rt.behaviors.entries.count());
    try std.testing.expectEqual(@as(usize, 1), rt.events.listeners.items.len);
    try std.testing.expectEqual(@as(usize, 1), rt.bindings.subscriptions.items.len);
    try std.testing.expectEqual(@as(usize, 1), rt.transitions.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), rt.tree.nodeCount());
    try std.testing.expect(rt.tree.resolveId(parent_id) == null);
    try std.testing.expect(rt.tree.resolveId(child_id) == null);
    try std.testing.expect(rt.tree.resolveId(sibling_id) != null);

    // destroyNode cleans up the remaining sibling node.
    rt.destroyNode(sibling);
    try std.testing.expectEqual(@as(usize, 3), unmounted);
    try std.testing.expectEqual(@as(usize, 0), rt.behaviors.entries.count());
    try std.testing.expectEqual(@as(usize, 0), rt.events.listeners.items.len);
    try std.testing.expectEqual(@as(usize, 0), rt.bindings.subscriptions.items.len);
    try std.testing.expectEqual(@as(usize, 0), rt.transitions.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), rt.tree.nodeCount());
}

test "EventRouter.dispatch handles listener mutation during dispatch and stop_propagation" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel });
    const child = try tree.createNode(root, .{ .id = "child", .kind = .button });
    const root_id = tree.idOf(root).?;
    const child_id = tree.idOf(child).?;

    var router = ui_core.event_router.EventRouter.init(std.testing.allocator);
    defer router.deinit();

    const MutCtx = struct {
        router: *ui_core.event_router.EventRouter,
        target_id: ui_core.UiNodeId,
        first_calls: usize = 0,
        second_calls: usize = 0,
        root_bubble_calls: usize = 0,

        fn noop(_: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {}

        fn firstListener(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.first_calls += 1;
            // Remove all listeners on target_id and append many new ones to trigger reallocation.
            self.router.offNode(self.target_id);
            for (0..32) |_| {
                self.router.on(self.target_id, .click, false, noop, null) catch {};
            }
        }

        fn secondListener(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.second_calls += 1;
        }

        fn rootBubbleListener(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.root_bubble_calls += 1;
        }

        fn stopInCapture(_: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            ev.stopPropagation();
        }
    };

    var ctx = MutCtx{ .router = &router, .target_id = child_id };
    try router.on(child_id, .click, false, MutCtx.firstListener, &ctx);
    try router.on(child_id, .click, false, MutCtx.secondListener, &ctx);
    try router.on(root_id, .click, false, MutCtx.rootBubbleListener, &ctx);

    var ev = ui_core.event_router.UiEvent{
        .kind = .click,
        .target = child_id,
        .current_target = child_id,
    };
    try router.dispatch(&tree, child, &ev);

    // Both target listeners registered before dispatch ran, and bubble to root ran.
    try std.testing.expectEqual(@as(usize, 1), ctx.first_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.second_calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.root_bubble_calls);

    // Now test stop_propagation in capture phase stops target and bubble phases.
    try router.on(root_id, .click, true, MutCtx.stopInCapture, null);
    var ev2 = ui_core.event_router.UiEvent{
        .kind = .click,
        .target = child_id,
        .current_target = child_id,
    };
    try router.dispatch(&tree, child, &ev2);
    try std.testing.expect(ev2.stop_propagation);
    try std.testing.expectEqual(@as(usize, 1), ctx.root_bubble_calls);
}

test "EventRouter skips later listeners after their node is destroyed during dispatch" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();
    const target = try tree.createNode(null, .{ .id = "target", .kind = .button });
    const target_id = tree.idOf(target).?;
    var router = ui_core.event_router.EventRouter.init(std.testing.allocator);
    defer router.deinit();
    const Context = struct {
        tree: *ui_core.UiTree,
        target: usize,
        later_calls: usize = 0,
        fn destroy(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.tree.removeSubtree(self.target);
        }
        fn later(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.later_calls += 1;
        }
    };
    var context = Context{ .tree = &tree, .target = target };
    try router.on(target_id, .click, false, Context.destroy, &context);
    try router.on(target_id, .click, false, Context.later, &context);
    var event = ui_core.event_router.UiEvent{ .kind = .click, .target = target_id, .current_target = target_id };
    try router.dispatch(&tree, target, &event);
    try std.testing.expectEqual(@as(usize, 0), context.later_calls);
}

test "BindingStore.setAndNotify guards against same-key and cross-key reentrant loops" {
    var store = ui_core.binding.BindingStore.init(std.testing.allocator);
    defer store.deinit();

    const SameKeyCtx = struct {
        store: *ui_core.binding.BindingStore,
        calls: usize = 0,
        fn onChanged(raw: ?*anyopaque, _: []const u8, val: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            // Attempt infinite same-key reentrant feedback.
            self.store.setAndNotify("hp", .{ .int_ = val.int_ + 1 }) catch {};
        }
    };

    var same_ctx = SameKeyCtx{ .store = &store };
    const n1: ui_core.UiNodeId = @bitCast(@as(u64, 10));
    try store.subscribe("hp", n1, SameKeyCtx.onChanged, &same_ctx);
    try store.setAndNotify("hp", .{ .int_ = 1 });
    try std.testing.expectEqual(@as(usize, 1), same_ctx.calls);
    try std.testing.expectEqual(@as(i64, 1), store.get("hp").?.int_);
    try std.testing.expectEqual(@as(u32, 0), store.notify_depth);

    // Cross-key ping-pong loop: a -> b -> a -> ... (also creates new keys to exercise rehashing)
    const CrossCtx = struct {
        store: *ui_core.binding.BindingStore,
        calls: usize = 0,
        fn onA(raw: ?*anyopaque, _: []const u8, val: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            var buf: [16]u8 = undefined;
            const temp_key = std.fmt.bufPrint(&buf, "tmp_{d}", .{self.calls}) catch "tmp";
            _ = self.store.set(temp_key, .{ .int_ = 1 }) catch {};
            self.store.setAndNotify("b", .{ .int_ = val.int_ + 1 }) catch {};
        }
        fn onB(raw: ?*anyopaque, _: []const u8, val: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.store.setAndNotify("a", .{ .int_ = val.int_ + 1 }) catch {};
        }
    };

    var cross_ctx = CrossCtx{ .store = &store };
    const n2: ui_core.UiNodeId = @bitCast(@as(u64, 20));
    try store.subscribe("a", n2, CrossCtx.onA, &cross_ctx);
    try store.subscribe("b", n2, CrossCtx.onB, &cross_ctx);

    try store.setAndNotify("a", .{ .int_ = 1 });
    // "a" is still marked updating when "b" tries to write back to "a", so the 2-key cycle stops at 2.
    try std.testing.expectEqual(@as(usize, 2), cross_ctx.calls);
    try std.testing.expectEqual(@as(u32, 0), store.notify_depth);

    // Distinct-key chain k_0 -> k_1 -> ... -> k_20 exercises max_notify_depth cap.
    const ChainCtx = struct {
        store: *ui_core.binding.BindingStore,
        calls: usize = 0,
        fn onChain(raw: ?*anyopaque, _: []const u8, val: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            var buf: [16]u8 = undefined;
            const next_key = std.fmt.bufPrint(&buf, "chain_{d}", .{val.int_ + 1}) catch return;
            self.store.setAndNotify(next_key, .{ .int_ = val.int_ + 1 }) catch {};
        }
    };
    var chain_ctx = ChainCtx{ .store = &store };
    const n3: ui_core.UiNodeId = @bitCast(@as(u64, 30));
    for (0..25) |i| {
        var buf: [16]u8 = undefined;
        const key_name = try std.fmt.bufPrint(&buf, "chain_{d}", .{i});
        try store.subscribe(key_name, n3, ChainCtx.onChain, &chain_ctx);
    }
    try store.setAndNotify("chain_0", .{ .int_ = 0 });
    try std.testing.expectEqual(@as(usize, ui_core.binding.BindingStore.max_notify_depth), chain_ctx.calls);
    try std.testing.expectEqual(@as(u32, 0), store.notify_depth);
}

test "DragDropState.cancelDrag resets all transient fields and handleKeyCancel/handleFocusLost work" {
    var dd = ui_core.drag_drop.DragDropState{};
    dd.drag_threshold_px = 6.0;
    const src: ui_core.UiNodeId = @bitCast(@as(u64, 1));
    const tgt: ui_core.UiNodeId = @bitCast(@as(u64, 2));

    dd.beginDrag(src, .{ .item_id = 42, .count = 3 }, 100.0, 200.0);
    dd.updateDrag(150.0, 250.0, tgt);
    try std.testing.expect(dd.active);
    try std.testing.expect(dd.threshold_met);

    // Non-escape key does not cancel.
    try std.testing.expect(!dd.handleKeyCancel(false));
    try std.testing.expect(dd.active);

    // Escape key cancels and resets all transient fields.
    try std.testing.expect(dd.handleKeyCancel(true));
    try std.testing.expect(!dd.active);
    try std.testing.expect(dd.source_node == null);
    try std.testing.expect(dd.hover_target == null);
    try std.testing.expectEqual(@as(u64, 0), dd.payload.item_id);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), dd.pointer_x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), dd.pointer_y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), dd.start_x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), dd.start_y, 1e-6);
    try std.testing.expect(!dd.threshold_met);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), dd.drag_threshold_px, 1e-6);

    // Focus loss cancels active drag and returns false when already inactive.
    dd.beginDrag(src, .{ .item_id = 7 }, 10.0, 20.0);
    try std.testing.expect(dd.handleFocusLost());
    try std.testing.expect(!dd.active);
    try std.testing.expect(!dd.handleFocusLost());
}

test "TooltipState.update does not panic when viewport is smaller than tooltip" {
    var tip = ui_core.focus.TooltipState{ .delay_s = 0.0 };
    const node: ui_core.UiNodeId = @bitCast(@as(u64, 1));
    tip.update(node, 0.1, 20.0, 20.0, 120.0, 60.0, 50.0, 30.0);
    try std.testing.expect(tip.visible);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), tip.x, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), tip.y, 1e-5);
}

test "UiRouter.pop sanitizes focus when no restore target exists" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const screen_a = try tree.createNode(null, .{ .id = "screen_a", .kind = .panel });
    const screen_b = try tree.createNode(null, .{ .id = "screen_b", .kind = .panel });
    const btn_b = try tree.createNode(screen_b, .{ .id = "btn_b", .kind = .button, .focusable = true });

    var router = ui_core.router.UiRouter.init(std.testing.allocator);
    defer router.deinit();

    try router.push(&tree, tree.idOf(screen_a).?);
    try router.push(&tree, tree.idOf(screen_b).?);
    tree.setFocus(btn_b, true);
    try std.testing.expectEqual(@as(?usize, btn_b), tree.focused_node);

    _ = router.pop(&tree);
    // screen_b is now hidden, so focus must not remain trapped on btn_b.
    try std.testing.expect(tree.focused_node == null);
}

test "BehaviorHost.attach preserves previous behavior on OOM and defers mutations during callbacks" {
    const State = struct {
        id: u32,
        unmounted: *usize,
        host: ?*ui_core.behavior.BehaviorHost = null,
        other_id: ?ui_core.UiNodeId = null,
        self_id: ?ui_core.UiNodeId = null,
        updated: *usize,
        saw_other_after_detach: bool = false,

        fn onUnmount(self: *@This(), _: std.mem.Allocator) void {
            self.unmounted.* += 1;
        }

        fn onUpdate(self: *@This(), _: *ui_core.UiTree, _: ui_core.UiNodeId, _: f32) void {
            self.updated.* += 1;
            if (self.host) |h| {
                if (self.other_id) |oid| {
                    _ = h.detach(oid);
                    // During iteration, deferred detach hides state from getState,
                    // while iteration_depth > 0 keeps state alive until flush.
                    self.saw_other_after_detach = (h.getState(@This(), oid) == null);
                }
                if (self.self_id) |sid| {
                    _ = h.attach(@This(), sid, desc, @This(){
                        .id = 99,
                        .unmounted = self.unmounted,
                        .updated = self.updated,
                    }) catch {};
                }
            }
        }

        const desc = ui_core.behavior.BehaviorDescriptor(@This()){
            .unmount = onUnmount,
            .update = onUpdate,
        };
    };

    // 1. OOM during attach() must keep previous behavior intact and un-unmounted.
    {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var host = ui_core.behavior.BehaviorHost.init(failing.allocator());
        defer host.deinit();

        const node_id: ui_core.UiNodeId = @bitCast(@as(u64, 1));
        var unmounted: usize = 0;
        var updated: usize = 0;

        _ = try host.attach(State, node_id, State.desc, State{
            .id = 1,
            .unmounted = &unmounted,
            .updated = &updated,
        });

        // Force the very next allocation (State for replacement) to fail.
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, host.attach(State, node_id, State.desc, State{
            .id = 2,
            .unmounted = &unmounted,
            .updated = &updated,
        }));

        try std.testing.expectEqual(@as(usize, 0), unmounted);
        const kept = host.getState(State, node_id).?;
        try std.testing.expectEqual(@as(u32, 1), kept.id);
    }

    // 2. Deferred detach and attach during updateAll flush cleanly after iteration_depth == 0.
    {
        var tree = ui_core.UiTree.init(std.testing.allocator);
        defer tree.deinit();

        const n1 = try tree.createNode(null, .{ .id = "n1", .kind = .panel });
        const n2 = try tree.createNode(null, .{ .id = "n2", .kind = .panel });
        const id1 = tree.idOf(n1).?;
        const id2 = tree.idOf(n2).?;

        var host = ui_core.behavior.BehaviorHost.init(std.testing.allocator);
        defer host.deinit();

        var unmounted: usize = 0;
        var updated: usize = 0;

        const s1 = try host.attach(State, id1, State.desc, State{
            .id = 1,
            .unmounted = &unmounted,
            .host = &host,
            .other_id = id2,
            .self_id = id1,
            .updated = &updated,
        });
        _ = try host.attach(State, id2, State.desc, State{
            .id = 2,
            .unmounted = &unmounted,
            .updated = &updated,
        });

        host.updateAll(&tree, 0.016);

        // s1 ran update, deferred detach of id2 (so id2 did not run update) and deferred replace of id1.
        try std.testing.expectEqual(@as(u32, 0), host.iteration_depth);
        try std.testing.expect(s1.saw_other_after_detach);
        try std.testing.expectEqual(@as(usize, 1), updated);
        // Both old id2 and old id1 were unmounted when pending mutations flushed.
        try std.testing.expectEqual(@as(usize, 2), unmounted);
        try std.testing.expect(host.getState(State, id2) == null);
        try std.testing.expectEqual(@as(u32, 99), host.getState(State, id1).?.id);
    }
}

test "EventRouter.dispatch prevents slot-reuse delivery and recalculates local_x/local_y" {
    const er = ui_core.event_router;

    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel });
    const mid = try tree.createNode(root, .{ .id = "mid", .kind = .panel });
    const leaf = try tree.createNode(mid, .{ .id = "leaf", .kind = .button });

    tree.nodes.items[root].layout = .{ .x = 10, .y = 20, .width = 300, .height = 200 };
    tree.nodes.items[mid].layout = .{ .x = 30, .y = 50, .width = 200, .height = 100 };
    tree.nodes.items[leaf].layout = .{ .x = 70, .y = 90, .width = 80, .height = 40 };

    const root_id = tree.idOf(root).?;
    const mid_id = tree.idOf(mid).?;
    const leaf_id = tree.idOf(leaf).?;

    var router = er.EventRouter.init(std.testing.allocator);
    defer router.deinit();

    const Ctx = struct {
        tree: *ui_core.UiTree,
        router: *er.EventRouter,
        mid_idx: usize,
        root_cap_lx: f32 = 0,
        root_cap_ly: f32 = 0,
        leaf_lx: f32 = 0,
        leaf_ly: f32 = 0,
        root_bub_lx: f32 = 0,
        root_bub_ly: f32 = 0,
        reused_slot_calls: usize = 0,

        fn onRootCap(raw: ?*anyopaque, ev: *er.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.root_cap_lx = ev.local_x;
            self.root_cap_ly = ev.local_y;
            // Destroy `mid` (and `leaf`) and immediately reuse the freed slot(s).
            self.tree.removeSubtree(self.mid_idx);
            const spawned = self.tree.createNode(null, .{ .id = "spawned", .kind = .button }) catch return;
            const spawned_id = self.tree.idOf(spawned).?;
            self.router.on(spawned_id, .click, false, onSpawned, self) catch {};
        }

        fn onMidBub(_: ?*anyopaque, _: *er.UiEvent) void {
            unreachable;
        }

        fn onSpawned(raw: ?*anyopaque, _: *er.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.reused_slot_calls += 1;
        }

        fn onLeaf(raw: ?*anyopaque, ev: *er.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.leaf_lx = ev.local_x;
            self.leaf_ly = ev.local_y;
        }

        fn onRootBub(raw: ?*anyopaque, ev: *er.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.root_bub_lx = ev.local_x;
            self.root_bub_ly = ev.local_y;
        }
    };

    // First verify local_x / local_y calculation across capture -> target -> bubble.
    var ctx = Ctx{ .tree = &tree, .router = &router, .mid_idx = mid };
    try router.on(leaf_id, .click, false, Ctx.onLeaf, &ctx);
    try router.on(root_id, .click, false, Ctx.onRootBub, &ctx);

    var ev = er.UiEvent{
        .kind = .click,
        .target = leaf_id,
        .current_target = leaf_id,
        .pointer_x = 100,
        .pointer_y = 130,
        .button = 1,
        .pointer_id = 7,
        .click_count = 2,
        .timestamp_s = 12.5,
    };
    try router.dispatch(&tree, leaf, &ev);
    try std.testing.expectApproxEqAbs(@as(f32, 30.0), ctx.leaf_lx, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), ctx.leaf_ly, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 90.0), ctx.root_bub_lx, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 110.0), ctx.root_bub_ly, 1e-6);

    // Now register root capture that destroys mid+leaf and reuses their slots.
    try router.on(root_id, .click, true, Ctx.onRootCap, &ctx);
    try router.on(mid_id, .click, false, Ctx.onMidBub, &ctx);

    var ev2 = er.UiEvent{
        .kind = .click,
        .target = leaf_id,
        .current_target = leaf_id,
        .pointer_x = 100,
        .pointer_y = 130,
    };
    try router.dispatch(&tree, leaf, &ev2);
    try std.testing.expectApproxEqAbs(@as(f32, 90.0), ctx.root_cap_lx, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 110.0), ctx.root_cap_ly, 1e-6);
    try std.testing.expectEqual(@as(usize, 0), ctx.reused_slot_calls);
}

test "BindingStore: setAndNotify OOM leaves value unchanged and deferred unsubscribe avoids skips" {
    // 1. OOM during target snapshot leaves stored value and revision unchanged.
    {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var store = ui_core.binding.BindingStore.init(failing.allocator());
        defer store.deinit();

        const n1: ui_core.UiNodeId = @bitCast(@as(u64, 1));
        const noop = struct {
            fn cb(_: ?*anyopaque, _: []const u8, _: ui_core.binding.BindingValue) void {}
        }.cb;
        try store.subscribe("hp", n1, noop, null);
        try store.setAndNotify("hp", .{ .int_ = 10 });
        const rev_before = store.revision("hp");

        // Fail the snapshot allocation inside setAndNotify.
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, store.setAndNotify("hp", .{ .int_ = 99 }));
        try std.testing.expectEqual(@as(i64, 10), store.get("hp").?.int_);
        try std.testing.expectEqual(rev_before, store.revision("hp"));
    }

    // 2. Generational SubscriptionToken & deferred unsubscribe during notifyAll.
    {
        var store = ui_core.binding.BindingStore.init(std.testing.allocator);
        defer store.deinit();

        const Ctx = struct {
            store: *ui_core.binding.BindingStore,
            tok_b: ui_core.binding.SubscriptionToken = undefined,
            a_calls: usize = 0,
            b_calls: usize = 0,
            c_calls: usize = 0,

            fn onA(raw: ?*anyopaque, _: []const u8, _: ui_core.binding.BindingValue) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                self.a_calls += 1;
                // Unsubscribe B mid-notifyAll; C (registered after B) must still be notified.
                _ = self.store.unsubscribe(self.tok_b);
            }
            fn onB(raw: ?*anyopaque, _: []const u8, _: ui_core.binding.BindingValue) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                self.b_calls += 1;
            }
            fn onC(raw: ?*anyopaque, _: []const u8, _: ui_core.binding.BindingValue) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                self.c_calls += 1;
            }
        };

        var ctx = Ctx{ .store = &store };
        const n1: ui_core.UiNodeId = @bitCast(@as(u64, 1));
        const n2: ui_core.UiNodeId = @bitCast(@as(u64, 2));
        const n3: ui_core.UiNodeId = @bitCast(@as(u64, 3));

        _ = try store.set("k", .{ .int_ = 1 });
        _ = try store.subscribeWithToken("k", n1, Ctx.onA, &ctx);
        ctx.tok_b = try store.subscribeWithToken("k", n2, Ctx.onB, &ctx);
        _ = try store.subscribeWithToken("k", n3, Ctx.onC, &ctx);

        store.notifyAll();
        try std.testing.expectEqual(@as(usize, 1), ctx.a_calls);
        try std.testing.expectEqual(@as(usize, 0), ctx.b_calls);
        try std.testing.expectEqual(@as(usize, 1), ctx.c_calls);
        try std.testing.expectEqual(@as(u32, 0), store.notify_depth);
        try std.testing.expectEqual(@as(usize, 2), store.subscriptions.items.len);

        // Re-subscribing produces a new generation/id; stale tok_b cannot unsubscribe it.
        const tok_d = try store.subscribeWithToken("k", n2, Ctx.onB, &ctx);
        try std.testing.expect(tok_d != ctx.tok_b);
        try std.testing.expect(!store.unsubscribe(ctx.tok_b));
        try std.testing.expect(store.unsubscribe(tok_d));
    }
}

test "UiRuntime tree hooks forward measure, arrange, paint, and destroy_hook cleans up on removeSubtree" {
    const DrawCmdList = ui_core.runtime.DrawCmdList;
    const HookState = struct {
        measured: *usize,
        arranged: *usize,
        painted: *usize,
        unmounted: *usize,

        fn onMeasure(self: *@This(), _: *const ui_core.UiTree, _: ui_core.UiNodeId, _: f32, _: f32) ui_core.behavior.MeasureResult {
            self.measured.* += 1;
            return .{ .width = 123.0, .height = 45.0 };
        }
        fn onArrange(self: *@This(), _: *ui_core.UiTree, _: ui_core.UiNodeId, _: ui_core.UiRect) void {
            self.arranged.* += 1;
        }
        fn onPaint(self: *@This(), _: *const ui_core.UiTree, _: ui_core.UiNodeId, _: ui_core.UiRect, _: *DrawCmdList, _: std.mem.Allocator) anyerror!void {
            self.painted.* += 1;
        }
        fn onUnmount(self: *@This(), _: std.mem.Allocator) void {
            self.unmounted.* += 1;
        }

        const desc = ui_core.behavior.BehaviorDescriptor(@This()){
            .measure = onMeasure,
            .arrange = onArrange,
            .paint = onPaint,
            .unmount = onUnmount,
        };
    };

    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const root = try rt.tree.createNode(null, .{ .id = "root", .kind = .panel, .style = .{ .width = 400, .height = 300 } });
    const child = try rt.tree.createNode(root, .{ .id = "custom_child", .kind = .custom, .style = .{ .width_spec = .auto, .height_spec = .auto } });
    const cid = rt.tree.idOf(child).?;

    var measured: usize = 0;
    var arranged: usize = 0;
    var painted: usize = 0;
    var unmounted: usize = 0;

    _ = try rt.behaviors.attach(HookState, cid, HookState.desc, HookState{
        .measured = &measured,
        .arranged = &arranged,
        .painted = &painted,
        .unmounted = &unmounted,
    });

    rt.step(0.016, 0.016, 400, 300, 1.0);
    try std.testing.expect(measured > 0);
    try std.testing.expect(arranged > 0);
    try std.testing.expectApproxEqAbs(@as(f32, 123.0), rt.tree.nodes.items[child].layout.width, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 45.0), rt.tree.nodes.items[child].layout.height, 0.1);

    var cmds: DrawCmdList = .empty;
    defer cmds.deinit(std.testing.allocator);
    try rt.paint(std.testing.allocator, &cmds);
    try std.testing.expect(painted > 0);

    // Register event listener, transition, and drag state, then destroy directly via tree.removeSubtree.
    try rt.events.on(cid, .click, false, struct {
        fn call(_: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {}
    }.call, null);
    try rt.transitions.start(.{ .node = cid, .duration_s = 1.0, .from_alpha = 0.0, .to_alpha = 1.0 });
    rt.drag_drop.beginDrag(cid, .{}, 10, 10);

    rt.tree.removeSubtree(child);
    try std.testing.expectEqual(@as(usize, 1), unmounted);
    try std.testing.expectEqual(@as(usize, 0), rt.events.listeners.items.len);
    try std.testing.expectEqual(@as(usize, 0), rt.transitions.items.items.len);
    try std.testing.expect(!rt.drag_drop.active);
}

test "UiRuntime.stepWithInput dispatches EventRouter and BehaviorHost and respects preventDefault" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const btn = try rt.tree.createNode(null, .{
        .id = "btn",
        .kind = .button,
        .style = .{ .width = 100, .height = 40 },
    });
    const bid = rt.tree.idOf(btn).?;
    rt.step(0.016, 0.016, 400, 300, 1.0);

    var router_hits: usize = 0;
    var widget_hits: usize = 0;
    var block_default = false;

    const ListenerCtx = struct {
        hits: *usize,
        block: *bool,
        fn onDown(raw: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.hits.* += 1;
            if (self.block.*) ev.preventDefault();
        }
    };
    var lctx = ListenerCtx{ .hits = &router_hits, .block = &block_default };
    try rt.events.on(bid, .pointer_down, false, ListenerCtx.onDown, &lctx);

    const widget_fn = struct {
        fn call(raw: ?*anyopaque, _: *ui_core.UiTree, _: usize, ev: *ui_core.event_router.UiEvent, _: ?*anyopaque) bool {
            if (ev.kind == .pointer_down) {
                const hits: *usize = @ptrCast(@alignCast(raw.?));
                hits.* += 1;
            }
            return true;
        }
    }.call;

    // 1. Without preventDefault: both EventRouter listener and widget_dispatch_fn run.
    const consumed1 = try rt.stepWithInput(.{ .mouse_x = 20, .mouse_y = 20, .left_down = true, .left_clicked = true }, &widget_hits, widget_fn, null, 0.016, 400, 300, 1.0);
    try std.testing.expect(consumed1);
    try std.testing.expectEqual(@as(usize, 1), router_hits);
    try std.testing.expectEqual(@as(usize, 1), widget_hits);

    // 2. With preventDefault: EventRouter listener runs, widget_dispatch_fn is blocked.
    block_default = true;
    _ = try rt.stepWithInput(.{ .mouse_x = 20, .mouse_y = 20, .left_down = true, .left_clicked = true }, &widget_hits, widget_fn, null, 0.016, 400, 300, 1.0);
    try std.testing.expectEqual(@as(usize, 2), router_hits);
    try std.testing.expectEqual(@as(usize, 1), widget_hits);
}

test "official.ui.core module provides engine.ui.runtime/1 and engine.ui.tree/1 and cleans up on stop" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(ui_core.module());
    try app.initialize();

    try std.testing.expect(app.services.hasService("engine.ui.tree", 1));
    try std.testing.expect(app.services.hasService("engine.ui.runtime", 1));
    const rt_svc = try app.services.getService("engine.ui.runtime", 1);
    try std.testing.expectEqual(@as(u32, 1), rt_svc.major_version);

    const rt = app.resources.get(ui_core.runtime.UiRuntime).?;
    _ = try rt.tree.createNode(null, .{ .id = "hud_root", .kind = .panel });
    try std.testing.expectEqual(@as(usize, 1), rt.tree.nodeCount());
}

test "Custom behavior automatically runs measure, arrange, dispatchEvent, update, and paint via UiRuntime.stepWithInput and paint" {
    const DrawCmdList = ui_core.runtime.DrawCmdList;
    const FullBehavior = struct {
        measured: usize = 0,
        arranged: usize = 0,
        events: usize = 0,
        updated: usize = 0,
        painted: usize = 0,

        fn onMeasure(self: *@This(), _: *const ui_core.UiTree, _: ui_core.UiNodeId, _: f32, _: f32) ui_core.behavior.MeasureResult {
            self.measured += 1;
            return .{ .width = 140.0, .height = 48.0 };
        }
        fn onArrange(self: *@This(), _: *ui_core.UiTree, _: ui_core.UiNodeId, _: ui_core.UiRect) void {
            self.arranged += 1;
        }
        fn onEvent(self: *@This(), _: *ui_core.UiTree, _: ui_core.UiNodeId, raw_ev: *const anyopaque) bool {
            const ev: *const ui_core.event_router.UiEvent = @ptrCast(@alignCast(raw_ev));
            if (ev.kind == .pointer_down) {
                self.events += 1;
                return true;
            }
            return false;
        }
        fn onUpdate(self: *@This(), _: *ui_core.UiTree, _: ui_core.UiNodeId, _: f32) void {
            self.updated += 1;
        }
        fn onPaint(self: *@This(), _: *const ui_core.UiTree, _: ui_core.UiNodeId, rect: ui_core.UiRect, out_cmds: *DrawCmdList, alloc: std.mem.Allocator) anyerror!void {
            self.painted += 1;
            try out_cmds.append(alloc, .{ .rect = .{
                .x = rect.x,
                .y = rect.y,
                .width = rect.width,
                .height = rect.height,
                .color = .{ .r = 0.2, .g = 0.6, .b = 0.9, .a = 1.0 },
            } });
        }

        const desc = ui_core.behavior.BehaviorDescriptor(@This()){
            .measure = onMeasure,
            .arrange = onArrange,
            .event = onEvent,
            .update = onUpdate,
            .paint = onPaint,
        };
    };

    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const root = try rt.tree.createNode(null, .{ .id = "root", .kind = .panel, .style = .{ .width = 400, .height = 300, .padding = 0 } });
    const widget = try rt.tree.createNode(root, .{ .id = "custom_widget", .kind = .custom, .style = .{ .width_spec = .auto, .height_spec = .auto } });
    const wid = rt.tree.idOf(widget).?;

    const state = try rt.behaviors.attach(FullBehavior, wid, FullBehavior.desc, FullBehavior{});

    // Step 1: initial layout + update via stepWithInput(null, ...)
    _ = try rt.stepWithInput(null, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expect(state.measured > 0);
    try std.testing.expect(state.arranged > 0);
    try std.testing.expectEqual(@as(usize, 1), state.updated);

    // Step 2: pointer click inside widget's auto-measured (140x48) rect triggers dispatchEvent + update
    const consumed = try rt.stepWithInput(.{ .mouse_x = 30, .mouse_y = 20, .left_down = true, .left_clicked = true }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expect(consumed);
    try std.testing.expectEqual(@as(usize, 1), state.events);
    try std.testing.expectEqual(@as(usize, 2), state.updated);

    // Step 3: paint triggers behavior.paint automatically
    var cmds: DrawCmdList = .empty;
    defer cmds.deinit(std.testing.allocator);
    try rt.paint(std.testing.allocator, &cmds);
    try std.testing.expectEqual(@as(usize, 1), state.painted);
}

test "ComponentTemplate scoped IDs prevent collisions and mount/unmount clean up UiRuntime" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();
    rt.bindTreeHooks();

    var reg = ui_core.template.ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit(null);

    const Tracker = struct {
        mounts: usize = 0,
        unmounts: usize = 0,
        fn onMount(ctx: ?*anyopaque, _: *ui_core.template.ComponentInstance, _: *ui_core.UiTree, _: []const ui_core.template.PropEntry) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.mounts += 1;
        }
        fn onUnmount(ctx: ?*anyopaque, _: *ui_core.template.ComponentInstance, _: *ui_core.UiTree) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.unmounts += 1;
        }
    };
    var tracker = Tracker{};

    const tmpl = ui_core.template.ComponentTemplate{
        .name = "badge",
        .root = .{
            .scoped_id = "box",
            .kind = .panel,
            .children = &.{
                .{ .scoped_id = "label", .kind = .label, .text_prop = "title" },
            },
        },
        .on_mount = Tracker.onMount,
        .on_unmount = Tracker.onUnmount,
        .hook_ctx = &tracker,
    };

    const inst_a = try reg.instantiate(&rt.tree, null, &tmpl, .{
        .props = &.{.{ .name = "title", .value = .{ .string = "Alpha" } }},
        .stable_key = "badge_a",
    });
    const inst_b = try reg.instantiate(&rt.tree, null, &tmpl, .{
        .props = &.{.{ .name = "title", .value = .{ .string = "Beta" } }},
        .stable_key = "badge_b",
    });

    try std.testing.expectEqual(@as(usize, 2), tracker.mounts);
    const lbl_a = inst_a.find("label").?;
    const lbl_b = inst_b.find("label").?;
    try std.testing.expect(lbl_a != lbl_b);
    try std.testing.expectEqualStrings("Alpha", rt.tree.nodes.items[rt.tree.resolveId(lbl_a).?].text);
    try std.testing.expectEqualStrings("Beta", rt.tree.nodes.items[rt.tree.resolveId(lbl_b).?].text);

    try std.testing.expect(reg.unmount(&rt.tree, inst_a.scope.scope_id));
    try std.testing.expectEqual(@as(usize, 1), tracker.unmounts);
    try std.testing.expect(rt.tree.resolveId(lbl_a) == null);
    try std.testing.expect(rt.tree.resolveId(lbl_b) != null);
}

test "UiCanvas Path2D and fillPolygon emit mesh_2d draw commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var cmds: ui_core.runtime.DrawCmdList = .empty;
    var cv = ui_core.canvas.UiCanvas.init(alloc, &cmds);

    var path = ui_core.canvas.Path2D.init(alloc);
    try path.moveTo(10, 10);
    try path.lineTo(50, 10);
    try path.lineTo(30, 45);
    try path.close();
    try cv.fillPath(&path, .{ .r = 1, .g = 0.4, .b = 0.2, .a = 1 });

    const poly = [_][2]f32{ .{ 0, 0 }, .{ 20, 0 }, .{ 20, 20 }, .{ 0, 20 } };
    try cv.fillPolygon(&poly, .{ .r = 0.2, .g = 0.8, .b = 0.4, .a = 1 });

    var mesh_count: usize = 0;
    for (cmds.items) |cmd| {
        if (cmd == .mesh_2d) {
            mesh_count += 1;
            try std.testing.expect(cmd.mesh_2d.vertices.len >= 3);
            try std.testing.expect(cmd.mesh_2d.indices.len >= 3);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), mesh_count);
}

test "ImageFit.cover emits clip_push and clip_pop around image command" {
    var tree = ui_core.UiTree.init(std.testing.allocator);
    defer tree.deinit();

    _ = try tree.createNode(null, .{
        .id = "cover_img",
        .kind = .panel,
        .style = .{ .width = 100, .height = 80, .padding = 0, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
        .paint_extra = .{ .image = .{
            .texture_id = 42,
            .width = 200,
            .height = 100,
            .fit = .cover,
        } },
    });
    tree.layoutTree(400, 300);

    var cmds: ui_core.runtime.DrawCmdList = .empty;
    defer cmds.deinit(std.testing.allocator);
    try tree.paint(std.testing.allocator, &cmds);

    var push_idx: ?usize = null;
    var img_idx: ?usize = null;
    var pop_idx: ?usize = null;
    for (cmds.items, 0..) |cmd, idx| {
        switch (cmd) {
            .clip_push => if (push_idx == null) {
                push_idx = idx;
            },
            .image => img_idx = idx,
            .clip_pop => if (img_idx != null and pop_idx == null) {
                pop_idx = idx;
            },
            else => {},
        }
    }
    try std.testing.expect(push_idx != null and img_idx != null and pop_idx != null);
    try std.testing.expect(push_idx.? < img_idx.? and img_idx.? < pop_idx.?);
}

test "is_portal child escapes ancestor clip_children while preserving EventRouter ancestor propagation" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const clipped_parent = try rt.tree.createNode(null, .{
        .id = "clipped_parent",
        .kind = .panel,
        .style = .{ .width = 100, .height = 40, .clip_children = true, .padding = 0 },
    });
    const portal_child = try rt.tree.createNode(clipped_parent, .{
        .id = "portal_child",
        .kind = .button,
        .style = .{
            .position = .absolute,
            .left = 10,
            .top = 60,
            .width = 120,
            .height = 30,
            .is_portal = true,
            .bg_color = .{ .r = 0.9, .g = 0.2, .b = 0.2, .a = 1.0 },
        },
    });
    rt.step(0.016, 0.016, 400, 300, 1.0);

    var cmds: ui_core.runtime.DrawCmdList = .empty;
    defer cmds.deinit(std.testing.allocator);
    try rt.paint(std.testing.allocator, &cmds);

    // Portal child must be painted AFTER clipped_parent's clip_pop so it escapes clipping.
    var last_clip_pop: ?usize = null;
    var portal_rect_idx: ?usize = null;
    for (cmds.items, 0..) |cmd, idx| {
        switch (cmd) {
            .clip_pop => last_clip_pop = idx,
            .rect => |r| {
                if (r.color.r > 0.8 and r.color.g < 0.3) portal_rect_idx = idx;
            },
            .rounded_rect => |r| {
                if (r.color.r > 0.8 and r.color.g < 0.3) portal_rect_idx = idx;
            },
            else => {},
        }
    }
    try std.testing.expect(last_clip_pop != null and portal_rect_idx != null);
    try std.testing.expect(portal_rect_idx.? > last_clip_pop.?);

    // EventRouter still propagates capture -> target -> bubble through clipped_parent.
    const parent_id = rt.tree.idOf(clipped_parent).?;
    const child_id = rt.tree.idOf(portal_child).?;
    var trace = [2]u8{ 0, 0 };
    var trace_len: usize = 0;
    const Ctx = struct {
        buf: *[2]u8,
        len: *usize,
        fn onParent(_: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {}
        fn record(raw: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.buf[self.len.*] = if (ev.phase == .capture) 'C' else 'B';
            self.len.* += 1;
        }
    };
    var ctx = Ctx{ .buf = &trace, .len = &trace_len };
    try rt.events.on(parent_id, .pointer_down, true, Ctx.record, &ctx);
    try rt.events.on(parent_id, .pointer_down, false, Ctx.record, &ctx);

    const consumed = try rt.stepWithInput(.{ .mouse_x = 30, .mouse_y = 70, .left_down = true, .left_clicked = true }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expect(consumed);
    try std.testing.expectEqual(@as(usize, 2), trace_len);
    try std.testing.expectEqualStrings("CB", &trace);
    _ = child_id;
}

test "UiSurfaceRegistry.raycastWorldPlanar + UiRuntime.stepWithInput dispatches click into world_planar surface" {
    var surfaces = ui_core.surface.UiSurfaceRegistry.init(std.testing.allocator);
    defer surfaces.deinit();

    const surf_id = try surfaces.create(.world_planar, 400, 200, 1.0);
    const surf = surfaces.resolve(surf_id).?;
    surf.world_origin = .{ 0, 0, 5 };
    surf.world_right = .{ 1, 0, 0 };
    surf.world_up = .{ 0, 1, 0 };
    surf.world_width = 4.0;
    surf.world_height = 2.0;

    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const btn = try rt.tree.createNode(null, .{
        .id = "world_btn",
        .kind = .button,
        .style = .{ .width = 400, .height = 200 },
    });
    const bid = rt.tree.idOf(btn).?;
    rt.step(0.016, 0.016, 400, 200, 1.0);

    var clicked: usize = 0;
    try rt.events.on(bid, .pointer_down, false, struct {
        fn call(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            const count: *usize = @ptrCast(@alignCast(raw.?));
            count.* += 1;
        }
    }.call, &clicked);

    const hit = surfaces.raycastWorldPlanar(surf_id, .{ 0, 0, 0 }, .{ 0, 0, 1 }).?;
    try std.testing.expectApproxEqAbs(@as(f32, 200.0), hit.local_x, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), hit.local_y, 0.5);

    const consumed = try rt.stepWithInput(.{
        .mouse_x = hit.local_x,
        .mouse_y = hit.local_y,
        .left_down = true,
        .left_clicked = true,
    }, null, null, null, 0.016, 400, 200, 1.0);
    try std.testing.expect(consumed);
    try std.testing.expectEqual(@as(usize, 1), clicked);
}

test "Game HUD works using ui_core + UiRuntime without importing ui_plume" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const hud_root = try rt.tree.createNode(null, .{
        .id = "hud",
        .kind = .panel,
        .style = .{ .width = 320, .height = 120, .padding = 8, .gap = 6 },
    });
    const hp_label = try rt.tree.createNode(hud_root, .{
        .id = "hp_label",
        .kind = .label,
        .text = "HP: 100",
    });
    const heal_btn = try rt.tree.createNode(hud_root, .{
        .id = "heal_btn",
        .kind = .button,
        .text = "Heal",
        .style = .{ .width = 100, .height = 32 },
    });

    const hp_id = rt.tree.idOf(hp_label).?;
    const heal_id = rt.tree.idOf(heal_btn).?;

    try rt.bindings.subscribe("player.hp_text", hp_id, struct {
        fn onBind(raw: ?*anyopaque, _: []const u8, val: ui_core.binding.BindingValue) void {
            const runtime_ptr: *ui_core.runtime.UiRuntime = @ptrCast(@alignCast(raw.?));
            const idx = runtime_ptr.tree.findById("hp_label") orelse return;
            if (val == .text_) runtime_ptr.tree.setText(idx, val.text_) catch {};
        }
    }.onBind, &rt);

    try rt.bindings.setAndNotify("player.hp_text", .{ .text_ = "HP: 75" });
    try std.testing.expectEqualStrings("HP: 75", rt.tree.nodes.items[hp_label].text);

    var healed: usize = 0;
    try rt.events.on(heal_id, .pointer_down, false, struct {
        fn onHeal(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            const count: *usize = @ptrCast(@alignCast(raw.?));
            count.* += 1;
        }
    }.onHeal, &healed);

    _ = try rt.stepWithInput(null, null, null, null, 0.016, 320, 120, 1.0);
    const r = rt.tree.nodes.items[heal_btn].layout;
    const consumed = try rt.stepWithInput(.{
        .mouse_x = r.x + r.width * 0.5,
        .mouse_y = r.y + r.height * 0.5,
        .left_down = true,
        .left_clicked = true,
    }, null, null, null, 0.016, 320, 120, 1.0);
    try std.testing.expect(consumed);
    try std.testing.expectEqual(@as(usize, 1), healed);

    var cmds: ui_core.runtime.DrawCmdList = .empty;
    defer cmds.deinit(std.testing.allocator);
    try rt.paint(std.testing.allocator, &cmds);
    try std.testing.expect(cmds.items.len > 0);
}

test "UiRuntime.stepWithInput updates pointer state, dispatches enter/leave, and routes tab+key_down to new focus" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const root = try rt.tree.createNode(null, .{
        .id = "root",
        .kind = .panel,
        .style = .{ .width = 400, .height = 200, .padding = 0, .gap = 10 },
    });
    const btn_a = try rt.tree.createNode(root, .{
        .id = "btn_a",
        .kind = .button,
        .focusable = true,
        .style = .{ .width = 100, .height = 40 },
    });
    const btn_b = try rt.tree.createNode(root, .{
        .id = "btn_b",
        .kind = .button,
        .focusable = true,
        .style = .{ .width = 100, .height = 40 },
    });
    rt.step(0.016, 0.016, 400, 200, 1.0);

    const a_id = rt.tree.idOf(btn_a).?;
    const b_id = rt.tree.idOf(btn_b).?;

    var a_enter: usize = 0;
    var a_leave: usize = 0;
    var b_enter: usize = 0;
    var b_key_down: u16 = 0;
    try rt.events.on(a_id, .pointer_enter, false, struct {
        fn call(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            @as(*usize, @ptrCast(@alignCast(raw.?))).* += 1;
        }
    }.call, &a_enter);
    try rt.events.on(a_id, .pointer_leave, false, struct {
        fn call(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            @as(*usize, @ptrCast(@alignCast(raw.?))).* += 1;
        }
    }.call, &a_leave);
    try rt.events.on(b_id, .pointer_enter, false, struct {
        fn call(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            @as(*usize, @ptrCast(@alignCast(raw.?))).* += 1;
        }
    }.call, &b_enter);
    try rt.events.on(b_id, .key_down, false, struct {
        fn call(raw: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            @as(*u16, @ptrCast(@alignCast(raw.?))).* = ev.key_code;
        }
    }.call, &b_key_down);

    const ra = rt.tree.nodes.items[btn_a].layout;
    const rb = rt.tree.nodes.items[btn_b].layout;

    // Hover btn_a -> pointer_enter on btn_a, hovered_node == btn_a, pressed_node == btn_a.
    _ = try rt.stepWithInput(.{
        .mouse_x = ra.x + 10,
        .mouse_y = ra.y + 10,
        .left_down = true,
        .left_clicked = true,
    }, null, null, null, 0.1, 400, 200, 1.0);
    try std.testing.expectEqual(@as(?usize, btn_a), rt.tree.hovered_node);
    try std.testing.expectEqual(@as(?usize, btn_a), rt.tree.pressed_node);
    try std.testing.expectEqual(@as(usize, 1), a_enter);
    try std.testing.expectEqual(@as(usize, 0), a_leave);

    // Move to btn_b -> pointer_leave on btn_a, pointer_enter on btn_b.
    _ = try rt.stepWithInput(.{
        .mouse_x = rb.x + 10,
        .mouse_y = rb.y + 10,
        .left_down = false,
        .left_released = true,
    }, null, null, null, 0.1, 400, 200, 1.0);
    try std.testing.expectEqual(@as(?usize, btn_b), rt.tree.hovered_node);
    try std.testing.expect(rt.tree.pressed_node == null);
    try std.testing.expectEqual(@as(usize, 1), a_leave);
    try std.testing.expectEqual(@as(usize, 1), b_enter);

    // Focus btn_a, then press Tab + Enter in the same frame -> Enter must reach btn_b.
    rt.tree.setFocus(btn_a, true);
    _ = try rt.stepWithInput(.{
        .tab_pressed = true,
        .key_down_code = 40,
    }, null, null, null, 0.1, 400, 200, 1.0);
    try std.testing.expectEqual(@as(?usize, btn_b), rt.tree.focused_node);
    try std.testing.expectEqual(@as(u16, 40), b_key_down);
}

test "EventRouter and UiRuntime scale local_x/local_y with ui_scale and restore target metadata before behavior/widget" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const parent = try rt.tree.createNode(null, .{
        .id = "parent",
        .kind = .panel,
        .style = .{ .width = 200, .height = 100, .padding = 20 },
    });
    const child = try rt.tree.createNode(parent, .{
        .id = "child",
        .kind = .button,
        .style = .{ .width = 80, .height = 40 },
    });
    rt.tree.setScale(2.0);
    rt.step(0.016, 0.016, 400, 200, 1.0);

    const parent_id = rt.tree.idOf(parent).?;
    const child_id = rt.tree.idOf(child).?;
    const cr = rt.tree.nodes.items[child].layout; // x=20, y=20 in logical UI space

    var coords: [2]f32 = .{ -1, -1 };
    try rt.events.on(child_id, .pointer_down, false, struct {
        fn call(raw: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            const out: *[2]f32 = @ptrCast(@alignCast(raw.?));
            out[0] = ev.local_x;
            out[1] = ev.local_y;
        }
    }.call, &coords);
    // Bubble listener on parent to ensure EventRouter mutates current_target/phase during bubble.
    var bubbled = false;
    try rt.events.on(parent_id, .pointer_down, false, struct {
        fn call(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            @as(*bool, @ptrCast(@alignCast(raw.?))).* = true;
        }
    }.call, &bubbled);

    const BehaviorState = struct {
        phase: ui_core.event_router.EventPhase = .bubble,
        current_target: ui_core.UiNodeId = .{ .index = 0, .generation = 0 },
        local_x: f32 = -1,
        local_y: f32 = -1,
        consume: bool = true,
    };
    const bstate = try rt.behaviors.attach(BehaviorState, child_id, .{
        .event = struct {
            fn onEv(st: *BehaviorState, _: *ui_core.UiTree, _: ui_core.UiNodeId, ev_raw: *const anyopaque) bool {
                const ev: *const ui_core.event_router.UiEvent = @ptrCast(@alignCast(ev_raw));
                st.phase = ev.phase;
                st.current_target = ev.current_target;
                st.local_x = ev.local_x;
                st.local_y = ev.local_y;
                return st.consume;
            }
        }.onEv,
    }, BehaviorState{});

    var widget_called = false;
    const wfn = struct {
        fn call(
            _: ?*anyopaque,
            _: *ui_core.UiTree,
            _: usize,
            ev: *ui_core.event_router.UiEvent,
            user_data: ?*anyopaque,
        ) bool {
            if (ev.kind == .pointer_down) {
                @as(*bool, @ptrCast(@alignCast(user_data.?))).* = true;
            }
            return false;
        }
    }.call;

    // Screen coords (cr.x + 10) * 2.0 = (20 + 10) * 2 = 60 -> logical local_x = 10.
    _ = try rt.stepWithInput(.{
        .mouse_x = (cr.x + 10) * 2.0,
        .mouse_y = (cr.y + 5) * 2.0,
        .left_down = true,
        .left_clicked = true,
    }, null, wfn, &widget_called, 0.016, 400, 200, 1.0);

    const target_local_x = coords[0];
    const target_local_y = coords[1];
    try std.testing.expect(bubbled);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), target_local_x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), target_local_y, 0.01);
    try std.testing.expectEqual(ui_core.event_router.EventPhase.target, bstate.phase);
    try std.testing.expectEqual(child_id, bstate.current_target);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), bstate.local_x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), bstate.local_y, 0.01);
    // Behavior returned true -> default widget dispatch was suppressed.
    try std.testing.expect(!widget_called);
}

test "P1-01: stepWithInput lays out dirty tree before hitTest and event dispatch" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    // Create button without calling rt.step() first; layout is dirty.
    const btn = try rt.tree.createNode(null, .{
        .id = "late_btn",
        .kind = .button,
        .style = .{ .width = 100, .height = 40 },
    });
    const bid = rt.tree.idOf(btn).?;

    var hits: usize = 0;
    try rt.events.on(bid, .pointer_down, false, struct {
        fn call(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            @as(*usize, @ptrCast(@alignCast(raw.?))).* += 1;
        }
    }.call, &hits);

    const consumed = try rt.stepWithInput(.{
        .mouse_x = 25,
        .mouse_y = 20,
        .left_down = true,
        .left_clicked = true,
    }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expect(consumed);
    try std.testing.expectEqual(@as(usize, 1), hits);
}

test "P1-02: release without prior press on button never emits click" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const btn = try rt.tree.createNode(null, .{
        .id = "btn",
        .kind = .button,
        .style = .{ .width = 100, .height = 40 },
    });
    const bid = rt.tree.idOf(btn).?;

    var up_count: usize = 0;
    var click_count: usize = 0;
    try rt.events.on(bid, .pointer_up, false, struct {
        fn call(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            @as(*usize, @ptrCast(@alignCast(raw.?))).* += 1;
        }
    }.call, &up_count);
    try rt.events.on(bid, .click, false, struct {
        fn call(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            @as(*usize, @ptrCast(@alignCast(raw.?))).* += 1;
        }
    }.call, &click_count);

    // 1. Press outside the UI (at 300, 250).
    _ = try rt.stepWithInput(.{
        .mouse_x = 300,
        .mouse_y = 250,
        .left_down = true,
        .left_clicked = true,
    }, null, null, null, 0.016, 400, 300, 1.0);
    // 2. Release over the button -> pointer_up fires, click must NOT fire.
    _ = try rt.stepWithInput(.{
        .mouse_x = 20,
        .mouse_y = 20,
        .left_down = false,
        .left_released = true,
    }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expectEqual(@as(usize, 1), up_count);
    try std.testing.expectEqual(@as(usize, 0), click_count);

    // 3. Valid press + release on the button -> click fires.
    _ = try rt.stepWithInput(.{
        .mouse_x = 20,
        .mouse_y = 20,
        .left_down = true,
        .left_clicked = true,
    }, null, null, null, 0.016, 400, 300, 1.0);
    _ = try rt.stepWithInput(.{
        .mouse_x = 20,
        .mouse_y = 20,
        .left_down = false,
        .left_released = true,
    }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expectEqual(@as(usize, 2), up_count);
    try std.testing.expectEqual(@as(usize, 1), click_count);
}

test "P1-03: preventDefault on pointer_down prevents pointer capture and pressed state" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const btn = try rt.tree.createNode(null, .{
        .id = "btn",
        .kind = .button,
        .style = .{ .width = 100, .height = 40 },
    });
    const bid = rt.tree.idOf(btn).?;

    var click_count: usize = 0;
    try rt.events.on(bid, .pointer_down, false, struct {
        fn call(_: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            ev.preventDefault();
        }
    }.call, null);
    try rt.events.on(bid, .click, false, struct {
        fn call(raw: ?*anyopaque, _: *ui_core.event_router.UiEvent) void {
            @as(*usize, @ptrCast(@alignCast(raw.?))).* += 1;
        }
    }.call, &click_count);

    _ = try rt.stepWithInput(.{
        .mouse_x = 20,
        .mouse_y = 20,
        .left_down = true,
        .left_clicked = true,
    }, null, null, null, 0.016, 400, 300, 1.0);

    try std.testing.expectEqual(@as(?usize, btn), rt.tree.hovered_node);
    try std.testing.expect(rt.tree.pointer_capture_node == null);
    try std.testing.expect(rt.tree.pressed_node == null);
    try std.testing.expect(rt.pressed_pointer_target == null);

    // Releasing afterwards should also not emit click.
    _ = try rt.stepWithInput(.{
        .mouse_x = 20,
        .mouse_y = 20,
        .left_down = false,
        .left_released = true,
    }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expectEqual(@as(usize, 0), click_count);
}

test "P1-04: EventRouter.setCurrentTarget applies inverse accumulated UiTransform2D" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const parent = try rt.tree.createNode(null, .{
        .id = "parent",
        .kind = .panel,
        .style = .{
            .width = 200,
            .height = 100,
            .padding = 0,
            .transform = .{ .translate_x = 40, .translate_y = 20, .scale_x = 1.0, .scale_y = 1.0 },
        },
    });
    const child = try rt.tree.createNode(parent, .{
        .id = "child",
        .kind = .button,
        .style = .{
            .width = 100,
            .height = 40,
            .transform = .{ .translate_x = 0, .translate_y = 0, .scale_x = 2.0, .scale_y = 2.0 },
        },
    });
    rt.step(0.016, 0.016, 400, 300, 1.0);

    const parent_id = rt.tree.idOf(parent).?;
    const child_id = rt.tree.idOf(child).?;

    var child_local: [2]f32 = .{ -1, -1 };
    var parent_local: [2]f32 = .{ -1, -1 };
    try rt.events.on(child_id, .pointer_down, false, struct {
        fn call(raw: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            const out: *[2]f32 = @ptrCast(@alignCast(raw.?));
            out[0] = ev.local_x;
            out[1] = ev.local_y;
        }
    }.call, &child_local);
    try rt.events.on(parent_id, .pointer_down, false, struct {
        fn call(raw: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            const out: *[2]f32 = @ptrCast(@alignCast(raw.?));
            out[0] = ev.local_x;
            out[1] = ev.local_y;
        }
    }.call, &parent_local);

    // Child layout is (0,0,100,40) with center (50,20). Scaled 2x around center + parent translate (40,20):
    // Rendered top-left of child is (40 + (0 - 50), 20 + (0 - 20)) = (-10, 0)? Wait:
    // draw_rect.x = 0 + (100 - 200)*0.5 + 40 = -10; draw_rect.y = 0 + (40 - 80)*0.5 + 20 = 0.
    // Center of child is at (40 + 50, 20 + 20) = (90, 40).
    // Click at (90, 40) -> child local = (50, 20), parent local = (50, 20).
    _ = try rt.stepWithInput(.{
        .mouse_x = 90,
        .mouse_y = 40,
        .left_down = true,
        .left_clicked = true,
    }, null, null, null, 0.016, 400, 300, 1.0);

    try std.testing.expectApproxEqAbs(@as(f32, 50.0), child_local[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), child_local[1], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), parent_local[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), parent_local[1], 0.01);
}

test "P1-05: stepWithInputDetailed reports granular consumption per input device" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();

    const panel = try rt.tree.createNode(null, .{
        .id = "panel",
        .kind = .panel,
        .style = .{ .width = 200, .height = 100 },
    });
    const tb = try rt.tree.createNode(panel, .{
        .id = "tb",
        .kind = .textbox,
        .focusable = true,
        .style = .{ .width = 120, .height = 30 },
    });
    rt.step(0.016, 0.016, 400, 300, 1.0);

    // 1. Passive hover over panel -> no device consumed.
    const hover_c = try rt.stepWithInputDetailed(.{
        .mouse_x = 150,
        .mouse_y = 50,
    }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expect(!hover_c.pointer);
    try std.testing.expect(!hover_c.wheel);
    try std.testing.expect(!hover_c.keyboard);
    try std.testing.expect(!hover_c.text);

    // 2. Wheel over panel -> only wheel consumed.
    const wheel_c = try rt.stepWithInputDetailed(.{
        .mouse_x = 150,
        .mouse_y = 50,
        .wheel_dy = -1.0,
    }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expect(!wheel_c.pointer);
    try std.testing.expect(wheel_c.wheel);
    try std.testing.expect(!wheel_c.keyboard);

    // 3. Click on panel -> pointer consumed.
    const click_c = try rt.stepWithInputDetailed(.{
        .mouse_x = 150,
        .mouse_y = 50,
        .left_down = true,
        .left_clicked = true,
    }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expect(click_c.pointer);
    try std.testing.expect(!click_c.keyboard);

    // Release.
    _ = try rt.stepWithInputDetailed(.{
        .mouse_x = 150,
        .mouse_y = 50,
        .left_down = false,
        .left_released = true,
    }, null, null, null, 0.016, 400, 300, 1.0);

    // 4. Focus textbox -> keyboard and text consumed.
    rt.tree.setFocus(tb, true);
    const tb_c = try rt.stepWithInputDetailed(.{
        .text = "a",
    }, null, null, null, 0.016, 400, 300, 1.0);
    try std.testing.expect(!tb_c.pointer);
    try std.testing.expect(tb_c.keyboard);
    try std.testing.expect(tb_c.text);
}

test "P1-09: UiRuntime.components unmounts and cleans up on destroySubtree and deinit" {
    var rt = ui_core.runtime.UiRuntime.init(std.testing.allocator);
    defer rt.deinit();
    rt.bindTreeHooks();

    const Tracker = struct {
        unmounts: usize = 0,
        fn onUnmount(ctx: ?*anyopaque, _: *ui_core.template.ComponentInstance, _: *ui_core.UiTree) void {
            @as(*usize, @ptrCast(@alignCast(ctx.?))).* += 1;
        }
    };
    var unmounts: usize = 0;

    const tmpl = ui_core.template.ComponentTemplate{
        .name = "item",
        .root = .{
            .scoped_id = "root",
            .kind = .panel,
            .children = &.{
                .{ .scoped_id = "lbl", .kind = .label, .text = "hi" },
            },
        },
        .on_unmount = Tracker.onUnmount,
        .hook_ctx = &unmounts,
    };

    const container = try rt.tree.createNode(null, .{ .id = "container", .kind = .panel });
    const inst1 = try rt.components.instantiate(&rt.tree, container, &tmpl, .{ .stable_key = "k1" });
    const scope1 = inst1.scope.scope_id;

    const inst2 = try rt.components.instantiate(&rt.tree, null, &tmpl, .{ .stable_key = "k2" });
    const scope2 = inst2.scope.scope_id;

    // Destroying container subtree must clean up inst1 via onDestroyHook -> onNodeDestroyed.
    rt.destroySubtree(container);
    try std.testing.expectEqual(@as(usize, 1), unmounts);
    try std.testing.expect(rt.components.getInstance(scope1) == null);
    try std.testing.expect(rt.components.findByKey("k1") == null);
    try std.testing.expect(rt.components.getInstance(scope2) != null);

    // Explicitly unmountAll (as deinit does) cleans up remaining inst2.
    rt.components.unmountAll(&rt.tree);
    try std.testing.expectEqual(@as(usize, 2), unmounts);
    try std.testing.expect(rt.components.getInstance(scope2) == null);
}

test "BindingStore: setAndNotify skips listeners unsubscribed mid-notify and ignores listeners added mid-notify" {
    var store = ui_core.binding.BindingStore.init(std.testing.allocator);
    defer store.deinit();

    const Ctx = struct {
        store: *ui_core.binding.BindingStore,
        tok_b: ui_core.binding.SubscriptionToken = undefined,
        calls: [4]usize = .{ 0, 0, 0, 0 },

        fn onA(raw: ?*anyopaque, _: []const u8, _: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls[0] += 1;
            _ = self.store.unsubscribe(self.tok_b);
            _ = self.store.subscribeWithToken("k", @bitCast(@as(u64, 4)), onD, self) catch {};
        }
        fn onB(raw: ?*anyopaque, _: []const u8, _: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls[1] += 1;
        }
        fn onC(raw: ?*anyopaque, _: []const u8, _: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls[2] += 1;
        }
        fn onD(raw: ?*anyopaque, _: []const u8, _: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls[3] += 1;
        }
    };

    var ctx = Ctx{ .store = &store };
    _ = try store.subscribeWithToken("k", @bitCast(@as(u64, 1)), Ctx.onA, &ctx);
    ctx.tok_b = try store.subscribeWithToken("k", @bitCast(@as(u64, 2)), Ctx.onB, &ctx);
    _ = try store.subscribeWithToken("k", @bitCast(@as(u64, 3)), Ctx.onC, &ctx);

    try store.setAndNotify("k", .{ .int_ = 1 });
    try std.testing.expectEqual([4]usize{ 1, 0, 1, 0 }, ctx.calls);
    try std.testing.expectEqual(@as(usize, 3), store.subscriptions.items.len);

    try store.setAndNotify("k", .{ .int_ = 2 });
    try std.testing.expectEqual([4]usize{ 2, 0, 2, 1 }, ctx.calls);
}
