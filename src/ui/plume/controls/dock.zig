//! Docking layout for editor panels: tab groups arranged in a tree of splits, rearranged by
//! dragging a tab onto another group.

const std = @import("std");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const window = @import("window");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const sync = @import("../sync.zig");
const button = @import("button.zig");
const layout = @import("layout.zig");

/// Where a dragged panel lands relative to the target group.
pub const Zone = enum {
    /// Joins the group as a tab.
    center,
    left,
    right,
    top,
    bottom,
};

/// Docking layout owned by the application. It must keep a stable address after `init` and
/// outlive the widget manager's hooks.
pub const Dock = struct {
    pub const max_panels = 16;
    const max_nodes = 2 * max_panels - 1;
    const drag_threshold = 8.0;

    const Group = struct { items: [max_panels]u8 = undefined, count: u8 = 0, active: u8 = 0 };
    const Split = struct { stacked: bool, ratio: f32, a: u8, b: u8 };
    const Node = union(enum) { free, group: Group, split: Split };
    const Panel = struct {
        title: []const u8 = "",
        content: ui_core.UiNodeId = undefined,
        tab: ?ui_core.UiNodeId = null,
        closable: bool = false,
        close_button: ?ui_core.UiNodeId = null,
    };

    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    /// Container filled by the dock.
    host: ui_core.UiNodeId,
    stash: ui_core.UiNodeId,
    frame: ?ui_core.UiNodeId = null,
    panels: [max_panels]Panel = @splat(.{}),
    panel_count: u8 = 0,
    nodes: [max_nodes]Node = @splat(.free),
    /// Built widgets of each model node: a group's container or a split's divider.
    views: [max_nodes]?ui_core.UiNodeId = @splat(null),
    lists: [max_nodes]?ui_core.UiNodeId = @splat(null),
    root: u8 = 0,
    dirty: bool = true,
    drag_panel: ?u8 = null,
    drag_start: [2]f32 = .{ 0, 0 },

    const Hook = struct {
        dock: *Dock,

        fn run(self: *Hook, ctx: *const ui_widgets.SyncContext, _: ?ui_core.UiNodeId) void {
            self.dock.update(ctx) catch |err| std.log.scoped(.ui_plume).warn("dock update failed: {t}", .{err});
        }
    };

    /// Creates an empty dock filling `parent` and connects it to the widget frame.
    pub fn init(
        self: *Dock,
        tree: *ui_core.UiTree,
        mgr: *ui_widgets.WidgetManager,
        th: *const theme.UiTheme,
        parent: ?usize,
    ) !void {
        const host = try skin.createInherited(tree, parent, .{
            .id = "",
            .kind = .panel,
            .style = .{ .direction = .column, .width_spec = .{ .grow = 1.0 }, .height_spec = .{ .grow = 1.0 }, .padding = 0, .gap = 0 },
        }, .{});
        const stash = try skin.createInherited(tree, host, .{ .id = "", .kind = .panel, .style = .{ .visible = false } }, .{});
        self.* = .{ .tree = tree, .mgr = mgr, .th = th, .host = tree.idOf(host).?, .stash = tree.idOf(stash).? };
        self.nodes[0] = .{ .group = .{} };
        try mgr.addSync(Hook, self.host, .{ .dock = self }, Hook.run);
    }

    /// Adds a panel as a tab of the first group and returns the node to fill with its content.
    /// `title` must outlive the dock. Returns the panel number used by `move`.
    pub fn addPanel(self: *Dock, title: []const u8) !struct { panel: u8, content: usize } {
        if (self.panel_count >= max_panels) return error.TooManyItems;
        const content = try skin.createInherited(self.tree, self.tree.resolveId(self.stash).?, .{
            .id = "",
            .kind = .panel,
            .style = .{ .direction = .column, .width_spec = .{ .grow = 1.0 }, .padding = 6, .gap = 4 },
        }, .{});
        const panel = self.panel_count;
        self.panels[panel] = .{ .title = title, .content = self.tree.idOf(content).? };
        self.panel_count += 1;
        const group = &self.nodes[self.firstGroup(self.root)].group;
        group.items[group.count] = panel;
        group.count += 1;
        self.dirty = true;
        return .{ .panel = panel, .content = content };
    }

    /// Model node of the group holding `panel`.
    pub fn groupOf(self: *const Dock, panel: u8) ?u8 {
        for (self.nodes, 0..) |node, i| {
            if (node != .group) continue;
            if (std.mem.indexOfScalar(u8, node.group.items[0..node.group.count], panel) != null) return @intCast(i);
        }
        return null;
    }

    /// Number of tab groups currently shown.
    pub fn groupCount(self: *const Dock) usize {
        var n: usize = 0;
        for (self.nodes) |node| {
            if (node == .group) n += 1;
        }
        return n;
    }

    fn firstGroup(self: *const Dock, from: u8) u8 {
        var i = from;
        while (self.nodes[i] == .split) i = self.nodes[i].split.a;
        return i;
    }

    fn freeNode(self: *const Dock, skip: ?u8) ?u8 {
        for (self.nodes, 0..) |node, i| {
            if (node == .free and (skip == null or skip.? != i)) return @intCast(i);
        }
        return null;
    }

    fn parentOf(self: *const Dock, child: u8) ?u8 {
        for (self.nodes, 0..) |node, i| {
            if (node == .split and (node.split.a == child or node.split.b == child)) return @intCast(i);
        }
        return null;
    }

    /// Shows `panel` in its group.
    pub fn activate(self: *Dock, panel: u8) !void {
        const group = &self.nodes[self.groupOf(panel) orelse return error.UnknownPanel].group;
        group.active = @intCast(std.mem.indexOfScalar(u8, group.items[0..group.count], panel).?);
        self.dirty = true;
    }

    /// Shows or hides the close button of `panel`. Closing from it, by middle-clicking the tab or
    /// with `Delete` on the focused tab emits `.close_requested` on the content node, after the
    /// panel has closed.
    pub fn setClosable(self: *Dock, panel: u8, closable: bool) !void {
        if (panel >= self.panel_count) return error.UnknownPanel;
        self.panels[panel].closable = closable;
        self.dirty = true;
    }

    /// Whether `panel` is currently part of the layout.
    pub fn isOpen(self: *const Dock, panel: u8) bool {
        return self.groupOf(panel) != null;
    }

    /// Removes `panel` from the layout. Its content is kept and `open` brings it back.
    pub fn close(self: *Dock, panel: u8) !void {
        const source = self.groupOf(panel) orelse return error.UnknownPanel;
        _ = self.detach(panel, source);
        self.dirty = true;
    }

    /// Brings a closed panel back as the active tab of the first group.
    pub fn open(self: *Dock, panel: u8) !void {
        if (panel >= self.panel_count) return error.UnknownPanel;
        if (!self.isOpen(panel)) {
            const group = &self.nodes[self.firstGroup(self.root)].group;
            group.items[group.count] = panel;
            group.count += 1;
        }
        try self.activate(panel);
    }

    /// Takes `panel` out of group `source`, collapsing the group when it empties. Returns the
    /// nodes that changed place as `.{ from, to }`, so callers can follow a moved group.
    fn detach(self: *Dock, panel: u8, source: u8) ?[2]u8 {
        const group = &self.nodes[source].group;
        const at = std.mem.indexOfScalar(u8, group.items[0..group.count], panel).?;
        std.mem.copyForwards(u8, group.items[at .. group.count - 1], group.items[at + 1 .. group.count]);
        group.count -= 1;
        // The visible panel stays visible when a tab before it goes away.
        if (at < group.active) group.active -= 1;
        group.active = @min(group.active, group.count -| 1);
        if (group.count > 0) return null;
        // The last group stays, empty; otherwise the sibling takes the place of the parent split.
        const parent = self.parentOf(source) orelse return null;
        const split = self.nodes[parent].split;
        const sibling = if (split.a == source) split.b else split.a;
        self.nodes[parent] = self.nodes[sibling];
        self.nodes[sibling] = .free;
        self.nodes[source] = .free;
        return .{ sibling, parent };
    }

    /// Moves `panel` to the group holding `target`, as a tab or as a new region on one side.
    pub fn move(self: *Dock, panel: u8, target: u8, zone: Zone) !void {
        const source = self.groupOf(panel) orelse return error.UnknownPanel;
        var dest = self.groupOf(target) orelse return error.UnknownPanel;
        // A lone panel cannot split away from itself.
        if (source == dest and (zone == .center or self.nodes[source].group.count == 1)) return;

        if (self.detach(panel, source)) |moved| {
            if (dest == moved[0]) dest = moved[1];
        }

        if (zone == .center) {
            const into = &self.nodes[dest].group;
            into.items[into.count] = panel;
            into.active = into.count;
            into.count += 1;
        } else {
            const kept = self.freeNode(null) orelse return error.TooManyItems;
            const added = self.freeNode(kept) orelse return error.TooManyItems;
            self.nodes[kept] = self.nodes[dest];
            var fresh = Group{ .count = 1 };
            fresh.items[0] = panel;
            self.nodes[added] = .{ .group = fresh };
            const before = zone == .left or zone == .top;
            self.nodes[dest] = .{ .split = .{
                .stacked = zone == .top or zone == .bottom,
                .ratio = 0.5,
                .a = if (before) added else kept,
                .b = if (before) kept else added,
            } };
        }
        self.dirty = true;
    }

    /// Rebuilds the widgets after the model changed. Runs automatically every widget frame.
    pub fn rebuild(self: *Dock) !void {
        if (!self.dirty) return;
        const tree = self.tree;
        const stash = tree.resolveId(self.stash) orelse return error.InvalidNode;
        const host = tree.resolveId(self.host) orelse return error.InvalidNode;
        // Tabs are built again, so a focused one passes its focus on. Arrow keys depend on it.
        var focused_panel: ?usize = null;
        const focus_visible = tree.focus_visible;
        for (self.panels[0..self.panel_count], 0..) |*panel, p| {
            if (panel.tab) |tab| {
                if (tree.focused_node != null and tree.resolveId(tab) == tree.focused_node) focused_panel = p;
            }
            panel.tab = null;
            panel.close_button = null;
            if (tree.resolveId(panel.content)) |c| try tree.reparent(c, stash);
        }
        if (self.frame) |frame| {
            if (tree.resolveId(frame)) |f| tree.removeSubtree(f);
        }
        self.views = @splat(null);
        self.lists = @splat(null);
        const frame = try skin.create(tree, self.th, host, .{
            .id = "",
            .kind = .panel,
            .style = .{ .direction = .column, .width_spec = .{ .grow = 1.0 }, .height_spec = .{ .grow = 1.0 }, .padding = 0, .gap = 0 },
        }, .{ .part = .dock });
        self.frame = tree.idOf(frame).?;
        try self.build(self.root, frame);
        if (focused_panel) |p| {
            if (self.panels[p].tab) |tab| tree.setFocus(tree.resolveId(tab).?, focus_visible);
        }
        self.dirty = false;
        tree.markLayoutDirty();
    }

    fn build(self: *Dock, index: u8, parent: usize) !void {
        const tree = self.tree;
        switch (self.nodes[index]) {
            .free => {},
            .split => |split| {
                const handles = try layout.splitPane(tree, self.mgr, self.th, parent, .{
                    .orientation = if (split.stacked) .vertical else .horizontal,
                    .ratio = split.ratio,
                });
                self.views[index] = handles.divider;
                try self.build(split.a, handles.first);
                try self.build(split.b, handles.second);
            },
            .group => |group| {
                const root = try skin.create(tree, self.th, parent, .{
                    .id = "",
                    .kind = .panel,
                    .style = .{ .direction = .column, .width_spec = .{ .grow = 1.0 }, .height_spec = .{ .grow = 1.0 }, .padding = 0, .gap = 0, .bg_color = self.th.color(.pane_body_bg, .base), .bg_ref = theme.ref(.pane_body_bg, .base) },
                }, .{ .part = .dock_panel });
                self.views[index] = tree.idOf(root).?;
                const strip = try skin.create(tree, self.th, root, .{
                    .id = "",
                    .kind = .panel,
                    .style = .{ .direction = .row, .padding = 0, .gap = 1, .bg_color = self.th.color(.tab_strip_bg, .base), .bg_ref = theme.ref(.tab_strip_bg, .base) },
                }, .{ .part = .tab_strip, .min_height = .{ .metric = .row_height } });
                tree.nodes.items[strip].role = .tab_list;
                const list = tree.idOf(strip).?;
                self.lists[index] = list;
                const body = try skin.create(tree, self.th, root, .{
                    .id = "",
                    .kind = .panel,
                    .style = .{ .direction = .column, .width_spec = .{ .grow = 1.0 }, .height_spec = .{ .grow = 1.0 }, .padding = 0, .gap = 0, .clip_children = true },
                }, .{ .part = .tab_panel });
                for (group.items[0..group.count], 0..) |p, i| {
                    const panel = &self.panels[p];
                    const meta = try button.button(tree, self.mgr, self.th, strip, .{ .label = panel.title, .level = .base });
                    tree.nodes.items[tree.resolveId(meta.node).?].selected = i == group.active;
                    _ = try self.mgr.attach(meta.node, "", .{ .tabs = .{ .active_tab = i, .list = list } });
                    try sync.bind(self.mgr, self.th, tree, meta.node, .{ .tab = meta });
                    panel.tab = meta.node;
                    if (panel.closable) {
                        const tab = tree.resolveId(meta.node).?;
                        const close_meta = try button.button(tree, self.mgr, self.th, tab, .{ .icon = .close_x, .variant = .plain });
                        const close_node = &tree.nodes.items[tree.resolveId(close_meta.node).?];
                        close_node.style.position = .absolute;
                        close_node.style.right = 2;
                        close_node.style.top = 2;
                        close_node.style.width = 18;
                        close_node.style.height = 18;
                        close_node.style.min_height = 18;
                        close_node.style.min_width = 18;
                        tree.nodes.items[tab].style.padding_edges = .{ .left = 10, .right = 26, .top = 4, .bottom = 4 };
                        tree.nodes.items[tab].style.fit_text = true;
                        skin.rebase(tree, tree.resolveId(close_meta.node).?);
                        skin.rebase(tree, tab);
                        panel.close_button = close_meta.node;
                    }
                    if (i == group.active) {
                        if (tree.resolveId(panel.content)) |c| try tree.reparent(c, body);
                    }
                }
            },
        }
    }

    fn zoneAt(self: *const Dock, rect: ui_core.Rect, x: f32, y: f32) Zone {
        const fx = (x - rect.x) / @max(1, rect.width);
        const fy = (y - rect.y) / @max(1, rect.height);
        if (fx < 0.25) return .left;
        if (fx > 0.75) return .right;
        if (fy > 0.75) return .bottom;
        // The tab strip itself means "add as a tab", so the top zone starts below it.
        if (fy < 0.3 and y - rect.y > self.th.metrics.row_height) return .top;
        return .center;
    }

    fn update(self: *Dock, ctx: *const ui_widgets.SyncContext) !void {
        const tree = self.tree;
        const input = ctx.input;
        for (self.mgr.eventsSlice()) |ev| {
            for (&self.nodes, 0..) |*node, i| switch (node.*) {
                .split => |*split| {
                    if (ev.payload == .value_f64 and self.views[i] != null and std.meta.eql(ev.node, self.views[i].?)) {
                        split.ratio = @floatCast(ev.payload.value_f64);
                    }
                },
                .group => |*group| {
                    if (ev.payload == .value_index and self.lists[i] != null and std.meta.eql(ev.node, self.lists[i].?)) {
                        group.active = @intCast(ev.payload.value_index);
                        self.dirty = true;
                    }
                },
                .free => {},
            };
        }

        try self.closeRequested(input);

        if (input.wasMouseClicked(.left)) {
            self.drag_panel = null;
            if (tree.hitTest(input.mouse_x, input.mouse_y)) |hit| {
                for (self.panels[0..self.panel_count], 0..) |panel, p| {
                    const tab = tree.resolveId(panel.tab orelse continue) orelse continue;
                    if (!tree.isInSubtree(hit, tab)) continue;
                    // A press on the close button must not start a drag.
                    if (panel.close_button) |c| {
                        if (tree.resolveId(c)) |ci| {
                            if (tree.isInSubtree(hit, ci)) continue;
                        }
                    }
                    self.drag_panel = @intCast(p);
                    self.drag_start = .{ input.mouse_x, input.mouse_y };
                }
            }
        } else if (self.drag_panel) |panel| {
            if (input.wasKeyPressed(window.KeyCode.escape)) {
                self.drag_panel = null;
            } else if (!input.isMouseDown(.left)) {
                self.drag_panel = null;
                if (std.math.hypot(input.mouse_x - self.drag_start[0], input.mouse_y - self.drag_start[1]) >= drag_threshold) {
                    try self.drop(panel, input.mouse_x, input.mouse_y);
                }
            }
        }
        try self.rebuild();
    }

    fn closeRequested(self: *Dock, input: *const window.InputService) !void {
        const tree = self.tree;
        const middle = if (input.wasMouseClicked(.middle)) tree.hitTest(input.mouse_x, input.mouse_y) else null;
        for (self.panels[0..self.panel_count], 0..) |panel, p| {
            const tab = tree.resolveId(panel.tab orelse continue) orelse continue;
            if (!panel.closable) continue;
            var wanted = if (panel.close_button) |c| self.mgr.activated(c) else false;
            if (middle) |hit| wanted = wanted or tree.isInSubtree(hit, tab);
            if (tree.focused_node == tab and input.wasKeyPressed(window.KeyCode.delete)) wanted = true;
            if (!wanted) continue;
            try self.close(@intCast(p));
            try self.mgr.event_queue.push(.{ .node = panel.content, .payload = .{ .close_requested = {} } });
            return;
        }
    }

    fn drop(self: *Dock, panel: u8, x: f32, y: f32) !void {
        const hit = self.tree.hitTest(x, y) orelse return;
        for (self.nodes, 0..) |node, i| {
            if (node != .group or node.group.count == 0) continue;
            const view = self.tree.resolveId(self.views[i] orelse continue) orelse continue;
            if (!self.tree.isInSubtree(hit, view)) continue;
            var target = node.group.items[0];
            // Dropping on its own group splits against one of the other tabs.
            if (target == panel and node.group.count > 1) target = node.group.items[1];
            return self.move(panel, target, self.zoneAt(self.tree.nodes.items[view].layout, x, y));
        }
    }
};
