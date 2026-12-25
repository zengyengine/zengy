//! App with a Plume tree and a scripted pointer and keyboard, shared by the Plume tests.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");

pub const Fixture = struct {
    app: engine.App,
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *ui_plume.UiTheme,
    input: *window.InputService,

    pub fn init(f: *Fixture) !void {
        f.app = engine.App.init(testing.allocator, .{});
        errdefer f.app.deinit();
        try f.app.registerModule(window.module());
        try f.app.registerModule(graphics.module());
        try f.app.registerModule(ui_core.module());
        try f.app.registerModule(ui_widgets.module());
        try f.app.registerModule(ui_plume.module());
        try f.app.initialize();
        f.tree = ui_core.treeOf(&f.app).?;
        f.mgr = f.app.resources.get(ui_widgets.WidgetManager).?;
        f.th = f.app.resources.get(ui_plume.UiTheme).?;
        f.input = @ptrCast(@alignCast(@constCast((try f.app.services.getService("engine.input", 1)).api_ptr)));
    }

    pub fn deinit(f: *Fixture) void {
        f.app.deinit();
    }

    pub fn frame(f: *Fixture) !void {
        try f.mgr.processFrame(f.tree, f.input, null, 800, 600);
        f.tree.layoutTree(800, 600);
    }

    pub fn node(f: *Fixture, id: ui_core.UiNodeId) *ui_core.UiNode {
        return &f.tree.nodes.items[f.tree.resolveId(id).?];
    }

    pub fn click(f: *Fixture, id: ui_core.UiNodeId) !void {
        const r = f.node(id).layout;
        f.input.beginFrame();
        f.input.injectMouseMove(r.x + r.width / 2, r.y + r.height / 2);
        f.input.injectMouseButton(.left, true);
        try f.frame();
        f.input.beginFrame();
        f.input.injectMouseButton(.left, false);
        try f.frame();
    }

    /// Presses and releases `code`, running one widget frame while it is down.
    pub fn press(f: *Fixture, code: u8) !void {
        f.input.beginFrame();
        f.input.injectKey(code, true);
        try f.frame();
        f.input.injectKey(code, false);
    }

    /// Holds `code` for one press frame and `repeats` auto-repeat frames, then releases it.
    pub fn hold(f: *Fixture, code: u8, repeats: usize) !void {
        f.input.beginFrame();
        f.input.injectKey(code, true);
        try f.frame();
        for (0..repeats) |_| {
            f.input.beginFrame();
            f.input.injectKeyRepeat(code);
            try f.frame();
        }
        f.input.injectKey(code, false);
    }

    pub fn focus(f: *Fixture, id: ui_core.UiNodeId) void {
        f.tree.setFocus(f.tree.resolveId(id).?, true);
    }
};

pub fn idle(f: *Fixture, frames: usize) !void {
    for (0..frames) |_| {
        f.input.beginFrame();
        try f.frame();
    }
}
