//! Styled Editor & Tooling Widget Kit (`official.ui.plume`).
//!
//! Built cleanly on top of `ui_core.UiTree` and `ui_widgets.WidgetManager`.
//! Provides contextual two-level theming (`SurfaceLevel`), `RoundedCorners`,
//! hierarchical containers (`Pane`, `SubPane`, `Group`), display helpers, and
//! cohesive controls.

const engine = @import("engine");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");

pub const palette = @import("palette.zig");
pub const style = @import("style.zig");
pub const skin = @import("skin.zig");
pub const svg = @import("svg.zig");
pub const sync = @import("sync.zig");
pub const tokens = @import("tokens.zig");
pub const theme = @import("theme.zig");
pub const theme_file = @import("theme_file.zig");
pub const rounded_corners = @import("rounded_corners.zig");
pub const containers = @import("containers.zig");
pub const display = @import("display.zig");
pub const controls = struct {
    pub const button = @import("controls/button.zig");
    pub const toggles = @import("controls/toggles.zig");
    pub const inputs = @import("controls/inputs.zig");
    pub const overlays = @import("controls/overlays.zig");
    pub const color_picker = @import("controls/color_picker.zig");
    pub const tooling = @import("controls/tooling.zig");
    pub const navigation = @import("controls/navigation.zig");
    pub const data = @import("controls/data.zig");
    pub const layout = @import("controls/layout.zig");
    pub const editor = @import("controls/editor.zig");
    pub const dock = @import("controls/dock.zig");
};

pub const UiTheme = theme.UiTheme;
pub const Part = style.Part;
pub const Paint = style.Paint;
pub const Patch = style.Patch;
pub const PartStyle = style.PartStyle;
pub const StyleSheet = style.StyleSheet;
pub const ThemeWatcher = theme_file.ThemeWatcher;
pub const SurfaceLevel = theme.SurfaceLevel;
pub const RoundedCorners = rounded_corners.RoundedCorners;

pub const MODULE_OWNER_ID: u64 = 2026;

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    try app.resources.insert(UiTheme, UiTheme.initDark());
    const th = app.resources.get(UiTheme).?;

    try app.services.register(.{
        .capability = "engine.ui.theme",
        .major_version = 1,
        .provider_id = "official.ui.plume",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = th,
        .api_size = @sizeOf(UiTheme),
    });

    if (app.resources.get(ui_widgets.WidgetManager)) |mgr| try sync.watchTheme(mgr, th);
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.get(ui_widgets.WidgetManager)) |mgr| sync.removeAll(mgr);
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(UiTheme);
}

/// Synchronizes hover/selection/editing styles across all bound `ui-plume` widgets. Widgets
/// created by Plume already synchronize themselves; this covers bindings attached by hand.
pub fn syncAll(tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, th: *const UiTheme) void {
    for (mgr.bindings.items) |b| {
        switch (b.behavior) {
            .menu_item => controls.overlays.syncMenuItem(tree, th, b.node),
            .list_item => controls.overlays.syncListRow(tree, th, b.node),
            .number_input => controls.inputs.syncNumberInput(tree, mgr, th, b.node),
            .text_input => controls.inputs.syncTextInput(tree, th, b.node),
            .disclosure => controls.tooling.syncTreeRow(tree, mgr, th, b.node),
            else => {},
        }
    }
}

/// Optional explicit Plume widget kind for behavior-driven styling.
pub const PlumeWidgetKind = enum {
    auto,
    menu_item,
    list_item,
    number_input,
    text_input,
    disclosure,
};

/// Behavior state attached to a node so `UiRuntime.step` automatically syncs its Plume theme.
pub const PlumeBehaviorState = struct {
    theme: *const UiTheme,
    mgr: ?*ui_widgets.WidgetManager = null,
    kind: PlumeWidgetKind = .auto,

    fn syncNode(self: *const PlumeBehaviorState, tree: *ui_core.UiTree, node_id: ui_core.UiNodeId) void {
        const resolved_kind: PlumeWidgetKind = if (self.kind != .auto) self.kind else blk: {
            const m = self.mgr orelse break :blk .auto;
            const b = m.findByNode(node_id) orelse break :blk .auto;
            break :blk switch (b.behavior) {
                .menu_item => .menu_item,
                .list_item => .list_item,
                .number_input => .number_input,
                .text_input => .text_input,
                .disclosure => .disclosure,
                else => .auto,
            };
        };

        switch (resolved_kind) {
            .menu_item => controls.overlays.syncMenuItem(tree, self.theme, node_id),
            .list_item => controls.overlays.syncListRow(tree, self.theme, node_id),
            .number_input => if (self.mgr) |m| controls.inputs.syncNumberInput(tree, m, self.theme, node_id),
            .text_input => controls.inputs.syncTextInput(tree, self.theme, node_id),
            .disclosure => if (self.mgr) |m| controls.tooling.syncTreeRow(tree, m, self.theme, node_id),
            .auto => {},
        }
    }

    fn onUpdate(self: *PlumeBehaviorState, tree: *ui_core.UiTree, node_id: ui_core.UiNodeId, _: f32) void {
        self.syncNode(tree, node_id);
    }

    pub const desc = ui_core.behavior.BehaviorDescriptor(@This()){
        .update = onUpdate,
    };
};

/// Callback signature for custom per-node Plume synchronization registered via `registerCustomSync`.
pub const CustomSyncFn = *const fn (ctx: ?*anyopaque, tree: *ui_core.UiTree, node_id: ui_core.UiNodeId, dt: f32) void;

/// Behavior state wrapping a user-provided `CustomSyncFn` for extensible Plume widgets.
pub const CustomSyncBehavior = struct {
    func: CustomSyncFn,
    ctx: ?*anyopaque = null,

    fn onUpdate(self: *CustomSyncBehavior, tree: *ui_core.UiTree, node_id: ui_core.UiNodeId, dt: f32) void {
        self.func(self.ctx, tree, node_id, dt);
    }

    pub const desc = ui_core.behavior.BehaviorDescriptor(@This()){
        .update = onUpdate,
    };
};

/// Attaches a `PlumeBehaviorState` to `node_id` on `rt.behaviors` so `UiRuntime.step`
/// keeps the node's Plume styling synchronized without manual per-frame `syncAll` calls.
pub fn attachPlumeBehavior(
    rt: *ui_core.runtime.UiRuntime,
    node_id: ui_core.UiNodeId,
    mgr: ?*ui_widgets.WidgetManager,
    th: *const UiTheme,
    kind: PlumeWidgetKind,
) !*PlumeBehaviorState {
    const state = try rt.behaviors.attach(PlumeBehaviorState, node_id, PlumeBehaviorState.desc, PlumeBehaviorState{
        .theme = th,
        .mgr = mgr,
        .kind = kind,
    });
    state.syncNode(&rt.tree, node_id);
    return state;
}

/// Registers a custom per-node synchronization callback on `rt.behaviors` using the same
/// `BehaviorHost` contract available to external packages.
pub fn registerCustomSync(
    rt: *ui_core.runtime.UiRuntime,
    node_id: ui_core.UiNodeId,
    func: CustomSyncFn,
    ctx: ?*anyopaque,
) !*CustomSyncBehavior {
    return rt.behaviors.attach(CustomSyncBehavior, node_id, CustomSyncBehavior.desc, CustomSyncBehavior{
        .func = func,
        .ctx = ctx,
    });
}

/// Synchronizes all `WidgetManager` bindings (when provided) and updates Plume behaviors on `rt`.
pub fn syncRuntime(rt: *ui_core.runtime.UiRuntime, mgr: ?*ui_widgets.WidgetManager, th: *const UiTheme) void {
    if (mgr) |m| {
        syncAll(&rt.tree, m, th);
    }
    rt.behaviors.updateAll(&rt.tree, 0.0);
}

/// Returns the `official.ui.plume` module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.ui.plume",
            .version = "0.3.0",
            .provides_capabilities = &.{"engine.ui.theme/1"},
            .required_capabilities = &.{ "engine.ui.tree/1", "engine.ui.widgets/1" },
        },
        .build = buildModule,
        .stop = stopModule,
    };
}
