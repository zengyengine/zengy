//! Headless UI testing harness (`UiTestHarness`) for deterministic automated UI tests.

const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const ui_core = @import("ui_core.zig");

/// Deterministic headless test driver wrapping a `UiTree` and `EventBus`.
pub const UiTestHarness = struct {
    allocator: std.mem.Allocator,
    tree: ui_core.UiTree,
    events: engine.EventBus,
    viewport_w: f32,
    viewport_h: f32,

    /// Initializes a headless `UiTestHarness` with the given logical viewport dimensions.
    pub fn init(allocator: std.mem.Allocator, viewport_w: f32, viewport_h: f32) UiTestHarness {
        return .{
            .allocator = allocator,
            .tree = ui_core.UiTree.init(allocator),
            .events = engine.EventBus.init(allocator, 256, .drop_oldest),
            .viewport_w = viewport_w,
            .viewport_h = viewport_h,
        };
    }

    /// Releases `UiTree` and `EventBus` resources.
    pub fn deinit(self: *UiTestHarness) void {
        self.tree.deinit();
        self.events.deinit();
    }

    /// Recomputes layout for the configured viewport.
    pub fn layout(self: *UiTestHarness) void {
        self.tree.layoutTree(self.viewport_w, self.viewport_h);
    }

    /// Simulates a pointer move to the center of node `id`.
    pub fn hoverId(self: *UiTestHarness, id: []const u8) !void {
        self.layout();
        const idx = self.tree.findById(id) orelse return error.NodeNotFound;
        const r = self.tree.nodes.items[idx].layout;
        _ = self.tree.updatePointer(r.x + r.width * 0.5, r.y + r.height * 0.5, false, false, false);
    }

    /// Simulates a pointer click at the center of node `id`.
    pub fn clickId(self: *UiTestHarness, id: []const u8) !bool {
        self.layout();
        const idx = self.tree.findById(id) orelse return error.NodeNotFound;
        const r = self.tree.nodes.items[idx].layout;
        return self.tree.handlePointerClick(r.x + r.width * 0.5, r.y + r.height * 0.5, &self.events);
    }

    /// Types UTF-8 text into the currently focused `.textbox` node.
    pub fn typeText(self: *UiTestHarness, text: []const u8) !bool {
        return self.tree.handleTextInput(text);
    }

    /// Asserts that node `id` exists and is effectively visible.
    pub fn assertVisible(self: *UiTestHarness, id: []const u8) !void {
        const idx = self.tree.findById(id) orelse return error.NodeNotFound;
        try std.testing.expect(self.tree.isEffectivelyVisible(idx));
    }

    /// Asserts that node `id` exists and its text equals `expected`.
    pub fn assertText(self: *UiTestHarness, id: []const u8, expected: []const u8) !void {
        const idx = self.tree.findById(id) orelse return error.NodeNotFound;
        try std.testing.expectEqualStrings(expected, self.tree.nodes.items[idx].text);
    }

    /// Paints the current tree into `out_cmds`.
    pub fn paint(self: *UiTestHarness, out_cmds: *std.ArrayList(graphics.DrawCommand)) !void {
        self.layout();
        try self.tree.paint(self.allocator, out_cmds);
    }
};
