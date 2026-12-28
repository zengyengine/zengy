//! Plume editor shell: menu bar, docked panels and the editor widget set.
//!
//! Run with: `zig build run-visual-plume-editor -Dzengy-profile=desktop`

const std = @import("std");
const engine = @import("engine");
const zengy = @import("zengy");
const window = @import("window");
const window_sdl3 = @import("window_sdl3");
const graphics = @import("graphics");
const draw_2d = @import("draw_2d");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");

const editor = ui_plume.controls.editor;
const layout = ui_plume.controls.layout;
const overlays = ui_plume.controls.overlays;
const tooling = ui_plume.controls.tooling;

/// Application-owned widget models; they need a stable address for the lifetime of the UI.
const Models = struct {
    dock: ui_plume.controls.dock.Dock = undefined,
    log: editor.LogModel = .{},
    curve: editor.Curve = .{},
    gradient: editor.Gradient = .{},
    drag: editor.DragAndDrop = .{},
    save_icon: ui_plume.svg.Icon = undefined,
    light: ui_plume.UiTheme = undefined,
};

var models: Models = .{};

/// Shows or hides `target` when the node it is registered on is activated.
const ShowOnActivate = struct {
    target: ui_core.UiNodeId,
    visible: bool = true,

    fn run(self: *ShowOnActivate, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        if (!ctx.manager.activated(node.?)) return;
        const idx = ctx.tree.resolveId(self.target) orelse return;
        ctx.tree.nodes.items[idx].style.visible = self.visible;
        ctx.tree.markLayoutDirty();
    }
};

const State = struct {
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input: *window.InputService,
    win: *window.WindowService,
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *ui_plume.UiTheme,
    rt: graphics.RenderTargetHandle,
    cmds: std.ArrayList(graphics.DrawCommand) = .empty,

    pub fn deinit(self: *State) void {
        self.cmds.deinit(self.app.allocator);
    }
};

fn update(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(State) orelse return;
    const px = window_sdl3.pixelSize(st.app);
    const dpi: f32 = if (px) |p| (if (p.dpi_scale > 0.0) p.dpi_scale else 1.0) else 1.0;
    const width: f32 = if (px) |p| @as(f32, @floatFromInt(p.width)) / dpi else 1280;
    const height: f32 = if (px) |p| @as(f32, @floatFromInt(p.height)) / dpi else 760;

    // One call drives widgets, automatic Plume styling, the dock and drag and drop.
    st.tree.layoutTree(width, height);
    try st.mgr.processFrameWithDt(st.tree, st.input, st.win, width, height, ctx.dt * 1000.0);
    if (models.drag.take()) |drop| {
        var buf: [64]u8 = undefined;
        models.log.append(.info, try std.fmt.bufPrint(&buf, "dropped asset {d}", .{drop.payload.item_id}));
    }
    st.tree.layoutTree(width, height);
}

fn render(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(State) orelse return;
    st.cmds.clearRetainingCapacity();
    try st.cmds.append(st.app.allocator, .{ .clear = st.th.color(.window_bg, .base) });
    try st.tree.paint(st.app.allocator, &st.cmds);
    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, st.cmds.items);
    _ = try st.gfx.present(st.rt);
}

fn buildUi(tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, th: *ui_plume.UiTheme) !void {
    const root = try tree.createNode(null, .{
        .id = "root",
        .kind = .panel,
        .style = .{ .direction = .column, .width_spec = .{ .percent = 100 }, .height_spec = .{ .percent = 100 }, .padding = 6, .gap = 6, .bg_color = th.color(.window_bg, .base) },
    });

    const bar = try tree.createNode(root, .{ .id = "", .kind = .panel, .style = .{ .direction = .row, .padding = 0, .gap = 4, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } } });
    const file = try overlays.menu(tree, mgr, th, bar, "File", .higher);
    tree.nodes.items[tree.resolveId(file.trigger.node).?].style.width = 90;
    _ = try layout.menuItemEx(tree, mgr, th, file, .{ .label = "Save", .shortcut = "Ctrl+S" });
    _ = try layout.menuItemEx(tree, mgr, th, file, .{ .label = "Revert", .disabled = true });
    try layout.menuSeparator(tree, th, file);
    _ = try layout.menuItemEx(tree, mgr, th, file, .{ .label = "Show grid", .kind = .checkbox, .checked = true });
    const recent = try layout.subMenu(tree, mgr, th, file, "Recent");
    _ = try overlays.menuItem(tree, mgr, th, recent, "level01.zscene", "recent");

    try models.drag.install(mgr);
    try models.dock.init(tree, mgr, th, root);
    const scene = try models.dock.addPanel("Scene");
    const inspector = try models.dock.addPanel("Inspector");
    const console = try models.dock.addPanel("Console");
    const assets = try models.dock.addPanel("Assets");
    try models.dock.move(inspector.panel, scene.panel, .right);
    try models.dock.move(console.panel, scene.panel, .bottom);
    try models.dock.move(assets.panel, console.panel, .center);
    const input_panel = try models.dock.addPanel("Input");
    try models.dock.move(input_panel.panel, console.panel, .center);
    try models.dock.setClosable(input_panel.panel, true);
    try models.dock.setClosable(assets.panel, true);
    try models.dock.activate(console.panel);
    try models.dock.rebuild();

    _ = try layout.searchInput(tree, mgr, th, scene.content, "Filter entities", "filter", .higher);
    const view = try tooling.treeView(tree, th, scene.content, .base);
    const world = try tooling.treeItem(tree, mgr, th, view, "World", true, "tree", .higher);
    _ = try tooling.treeItemEx(tree, mgr, th, world.children_box, "Camera", .{ .has_children = false }, "tree");
    _ = try tooling.treeItemEx(tree, mgr, th, world.children_box, "Player", .{ .has_children = false }, "tree");

    const insp = inspector.content;
    _ = try editor.numberProperty(tree, mgr, th, insp, "Mass", 4, 1, "mass", .higher);
    const position = try editor.propertyRow(tree, mgr, th, insp, "Position", .higher);
    _ = try editor.vectorInput(3, tree, mgr, th, position.value, .{ 1, 2, 3 }, "pos", .higher);
    const space = try editor.propertyRow(tree, mgr, th, insp, "Space", .higher);
    const Space = enum { local, world, view };
    _ = try editor.enumSelector(Space, tree, mgr, th, space.value, .world, "space", .higher);
    models.curve = editor.Curve.linear();
    _ = try models.curve.insert(0.35, 0.75);
    const falloff = try editor.propertyRow(tree, mgr, th, insp, "Falloff", .higher);
    _ = try editor.curveEditor(tree, mgr, th, falloff.value, &models.curve, 220, 100, "falloff", .higher);
    models.gradient = editor.Gradient.between(.{ .r = 0.1, .g = 0.2, .b = 0.8, .a = 1 }, .{ .r = 1, .g = 0.6, .b = 0.1, .a = 1 });
    const tint = try editor.propertyRow(tree, mgr, th, insp, "Tint ramp", .higher);
    _ = try editor.gradientEditor(tree, mgr, th, tint.value, &models.gradient, 220, 32, "tint", .higher);

    _ = try ui_plume.controls.inputs.textInput(tree, mgr, th, input_panel.content, .{ .text = "", .placeholder = "Type here", .level = .higher });
    var tabs = try layout.tabView(tree, mgr, th, input_panel.content, &.{ "Keys", "Notes" }, 0, "input-tabs", .base);
    try layout.enableTabReorder(mgr, &tabs);
    _ = try tooling.virtualKeyboard(tree, mgr, th, tabs.panels[0], "vk", .higher);

    const style_panel = try models.dock.addPanel("Style");
    try models.dock.move(style_panel.panel, inspector.panel, .bottom);
    try buildStylePanel(tree, mgr, th, style_panel.content);

    const about = try overlays.dialog(tree, th, "About", 320, 180, false);
    try layout.makeMovable(tree, mgr, about);
    _ = try layout.makeResizable(tree, mgr, th, about, .{ 240, 140 });
    _ = try ui_plume.display.label(tree, about.body, th, .floating, "Plume editor demo", .main);
    const ok = try ui_plume.controls.button.button(tree, mgr, th, about.footer, .{ .label = "OK", .variant = .primary });
    try mgr.addSync(ShowOnActivate, ok.node, .{ .target = about.backdrop, .visible = false }, ShowOnActivate.run);
    const about_item = try overlays.menuItem(tree, mgr, th, file, "About", "about");
    try mgr.addSync(ShowOnActivate, about_item, .{ .target = about.backdrop }, ShowOnActivate.run);

    models.log.append(.info, "editor started");
    models.log.append(.warning, "material 'rock' has no normal map");
    models.log.append(.err, "failed to import 'tree.fbx'");
    _ = try editor.console(tree, mgr, th, console.content, &models.log, 150, .base);

    var tiles: [4]ui_core.UiNodeId = undefined;
    _ = try editor.assetGrid(tree, mgr, th, assets.content, &.{
        .{ .label = "meshes", .icon = .folder },
        .{ .label = "rock.gltf" },
        .{ .label = "hero.gltf" },
        .{ .label = "level01" },
    }, 6, "asset", .base, &tiles);
    for (tiles, 0..) |tile, i| try models.drag.addSource(tile, .{ .kind = 1, .item_id = i }, "asset");
    try models.drag.addTarget(tree.idOf(scene.content).?, 1);
}

/// Widgets with their own look, an SVG icon and vertical tabs.
fn buildStylePanel(tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, th: *ui_plume.UiTheme, parent: usize) !void {
    const controls = ui_plume.controls;
    const tabs = try layout.tabViewEx(tree, mgr, th, parent, &.{ "Custom", "Light" }, 0, "style-tabs", .base, .{ .vertical = true, .strip_width = 90 });
    const body = tabs.panels[0];
    _ = try controls.button.button(tree, mgr, th, body, .{
        .shape = models.save_icon.shape(),
        .style = &.{
            .normal = .{ .bg = .hex("#24523b"), .border = .hex("#5fc48f"), .radius = 12, .icon_size = 18, .height = 32 },
            .hover = .{ .bg = .hex("#2f6b4d") },
        },
    });
    _ = try controls.inputs.slider(tree, mgr, th, body, .{
        .value = 60,
        .style = .{ .track = &.{ .normal = .{ .radius = 12 } }, .fill = &.{ .normal = .{ .bg = .hex("#ff9f43"), .radius = 12 } } },
    });
    _ = try controls.inputs.numberInput(tree, mgr, th, body, .{
        .value = .{ .f64 = std.math.pi / 4.0 },
        .max = 2 * std.math.pi,
        .min = 0,
        .wrap = true,
        .step = std.math.pi / 180.0,
        .units = .degrees,
    });

    try ui_plume.skin.setTheme(tree, tabs.panels[1], &models.light);
    _ = try controls.inputs.textInput(tree, mgr, th, tabs.panels[1], .{ .text = "Another theme" });
    _ = try controls.button.button(tree, mgr, th, tabs.panels[1], .{ .label = "Light", .variant = .primary });
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer {
        if (gpa.deinit() == .leak) std.debug.print("[visual-plume-editor] WARNING: memory leak detected\n", .{});
    }
    models.save_icon = try .parse(gpa.allocator(), @embedFile("save.svg"));
    defer models.save_icon.deinit();
    models.light = .initLight();
    var app = engine.App.init(gpa.allocator(), .{});
    defer app.deinit();

    try zengy.bootstrap.registerModules(&app, .{ .profile = .desktop });
    try app.resources.insert(window_sdl3.WindowConfig, .{ .title = "Zengy - Plume Editor", .width = 1280, .height = 760, .resizable = true });
    try app.scheduler.addSystem(.{ .name = "editor.update", .stage = .update, .run = update });
    try app.scheduler.addSystem(.{ .name = "editor.render", .stage = .render_extract, .run = render });
    try app.initialize();

    const win: *window.WindowService = @ptrCast(@alignCast(@constCast((try app.services.getService("engine.window", 1)).api_ptr)));
    const input: *window.InputService = @ptrCast(@alignCast(@constCast((try app.services.getService("engine.input", 1)).api_ptr)));
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast((try app.services.getService("engine.graphics.device", 1)).api_ptr)));
    const tree = ui_core.treeOf(&app).?;
    const mgr = app.resources.get(ui_widgets.WidgetManager).?;
    const th = app.resources.get(ui_plume.UiTheme).?;
    tree.measure_text_fn = draw_2d.measureTextWidth;
    tree.measure_text_with_font_fn = draw_2d.measureTextWidthWithFont;
    tree.measure_text_ctx = draw_2d.rendererOf(&app);

    try buildUi(tree, mgr, th);
    try app.resources.insert(State, .{
        .app = &app,
        .gfx = gfx,
        .input = input,
        .win = win,
        .tree = tree,
        .mgr = mgr,
        .th = th,
        .rt = try gfx.createSurface(1, 1280, 760),
    });
    try window_sdl3.runVisualLoop(&app);
}
