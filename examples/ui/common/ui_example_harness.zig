//! Shared headless harness for all `examples/ui/` demonstrations.
//!
//! Provides `ExampleContext` wrapping `UiRuntime`, `WidgetManager`, and
//! `ComponentRegistry` so each example stays focused on the feature it showcases.

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");

/// Reusable headless UI context for examples and automated validation.
pub const ExampleContext = struct {
    allocator: std.mem.Allocator,
    frame_arena: std.heap.ArenaAllocator,
    rt: ui_core.runtime.UiRuntime,
    widgets: ui_widgets.WidgetManager,
    components: ui_core.template.ComponentRegistry,
    cmds: std.ArrayList(graphics.DrawCommand),
    viewport_w: f32,
    viewport_h: f32,
    dpi_scale: f32 = 1.0,

    /// Initializes the UI runtime, widget manager, and component registry.
    pub fn init(allocator: std.mem.Allocator, viewport_w: f32, viewport_h: f32) ExampleContext {
        return .{
            .allocator = allocator,
            .frame_arena = std.heap.ArenaAllocator.init(allocator),
            .rt = ui_core.runtime.UiRuntime.init(allocator),
            .widgets = ui_widgets.WidgetManager.init(allocator),
            .components = ui_core.template.ComponentRegistry.init(allocator),
            .cmds = .empty,
            .viewport_w = viewport_w,
            .viewport_h = viewport_h,
        };
    }

    /// Releases all UI subsystems and draw command buffers.
    pub fn deinit(self: *ExampleContext) void {
        self.frame_arena.deinit();
        self.components.deinit(&self.rt.tree);
        self.widgets.deinit();
        self.rt.deinit();
    }

    /// Steps behaviors, transitions, toasts, and layout for `dt_s` seconds.
    pub fn step(self: *ExampleContext, dt_s: f32) void {
        self.rt.step(dt_s, dt_s, self.viewport_w, self.viewport_h, self.dpi_scale);
    }

    /// Dispatches an input snapshot through `EventRouter` and `BehaviorHost`, then steps layout.
    pub fn stepInput(
        self: *ExampleContext,
        input: ?ui_core.runtime.UiRuntime.UiInputSnapshot,
        dt_s: f32,
    ) !bool {
        return self.rt.stepWithInput(
            input,
            null,
            null,
            null,
            dt_s,
            self.viewport_w,
            self.viewport_h,
            self.dpi_scale,
        );
    }

    /// Lays out if dirty, clears previous commands, and paints the UI tree.
    pub fn paint(self: *ExampleContext) ![]const graphics.DrawCommand {
        self.rt.bindTreeHooks();
        self.rt.tree.setViewport(self.viewport_w, self.viewport_h, self.dpi_scale);
        self.rt.tree.layoutIfDirty(self.viewport_w, self.viewport_h);
        self.cmds = .empty;
        _ = self.frame_arena.reset(.retain_capacity);
        try self.rt.paint(self.frame_arena.allocator(), &self.cmds);
        return self.cmds.items;
    }

    /// Verifies that the latest paint pass produced at least one draw command.
    pub fn assertCommandsNonEmpty(self: *const ExampleContext) !void {
        try std.testing.expect(self.cmds.items.len > 0);
    }

    /// Convenience helper to create a panel node.
    pub fn addPanel(self: *ExampleContext, parent: ?usize, id: []const u8, style: ui_core.UiStyle) !usize {
        return self.rt.tree.createNode(parent, .{
            .id = id,
            .kind = .panel,
            .style = style,
        });
    }

    /// Convenience helper to create a label node.
    pub fn addLabel(
        self: *ExampleContext,
        parent: ?usize,
        id: []const u8,
        text: []const u8,
        style: ui_core.UiStyle,
    ) !usize {
        return self.rt.tree.createNode(parent, .{
            .id = id,
            .kind = .label,
            .text = text,
            .style = style,
        });
    }

    /// Convenience helper to create a focusable button node.
    pub fn addButton(
        self: *ExampleContext,
        parent: ?usize,
        id: []const u8,
        text: []const u8,
        action: []const u8,
        style: ui_core.UiStyle,
    ) !usize {
        return self.rt.tree.createNode(parent, .{
            .id = id,
            .kind = .button,
            .text = text,
            .action = action,
            .focusable = true,
            .style = style,
        });
    }

    /// Convenience helper to create a focusable textbox node.
    pub fn addTextbox(
        self: *ExampleContext,
        parent: ?usize,
        id: []const u8,
        text: []const u8,
        style: ui_core.UiStyle,
    ) !usize {
        return self.rt.tree.createNode(parent, .{
            .id = id,
            .kind = .textbox,
            .text = text,
            .focusable = true,
            .style = style,
        });
    }
};

/// Runs a headless example setup callback, steps, paints, and verifies non-empty draw commands.
pub fn runHeadless(
    allocator: std.mem.Allocator,
    viewport_w: f32,
    viewport_h: f32,
    comptime setupFn: fn (*ExampleContext) anyerror!void,
) !void {
    var ctx = ExampleContext.init(allocator, viewport_w, viewport_h);
    defer ctx.deinit();
    try setupFn(&ctx);
    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

/// Asserts that `cmds` contains at least one draw command.
pub fn assertCommandsNonEmpty(cmds: []const graphics.DrawCommand) !void {
    try std.testing.expect(cmds.len > 0);
}
