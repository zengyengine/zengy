//! Runtime UI example for plugin-owned animation settings and item spawning.

const std = @import("std");
const engine = @import("engine");
const zengy = @import("zengy");
const window = @import("window");
const window_sdl3 = @import("window_sdl3");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const plugin = @import("plugin");

const UiState = struct {
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input: *window.InputService,
    tree: *ui_core.UiTree,
    target: graphics.RenderTargetHandle,
    commands: std.ArrayList(graphics.DrawCommand),
};

fn updateUi(ctx: *engine.SystemContext) !void {
    const state = ctx.resources.get(UiState) orelse return;
    if (state.input.wasMouseClicked(.left)) {
        _ = state.tree.handlePointerClick(state.input.mouse_x, state.input.mouse_y, ctx.events);
    }
    const px = window_sdl3.pixelSize(state.app);
    const dpi: f32 = if (px) |p| (if (p.dpi_scale > 0.0) p.dpi_scale else 1.0) else 1.0;
    const w: f32 = if (px) |p| @as(f32, @floatFromInt(p.width)) / dpi else 1280.0;
    const h: f32 = if (px) |p| @as(f32, @floatFromInt(p.height)) / dpi else 720.0;
    state.tree.layoutTree(w, h);
}

fn renderUi(ctx: *engine.SystemContext) !void {
    const state = ctx.resources.get(UiState) orelse return;
    state.commands.clearRetainingCapacity();
    try state.commands.append(state.app.allocator, .{ .clear = .{ .r = 0.035, .g = 0.05, .b = 0.075, .a = 1.0 } });
    try state.tree.paint(state.app.allocator, &state.commands);
    try state.gfx.beginFrame(state.target);
    try state.gfx.submitDrawCommands(state.target, state.commands.items);
    _ = try state.gfx.present(state.target);
}

/// Starts the interactive plugin tools sample.
pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer if (gpa.deinit() == .leak) std.debug.print("[plugin-tools] memory leak detected\n", .{});
    const allocator = gpa.allocator();
    var app = engine.App.init(allocator, .{});
    defer app.deinit();

    try zengy.bootstrap.registerModules(&app, .{ .profile = .desktop, .renderer = .{ .ui = false } });
    try app.addPlugin(plugin.AnimationToolsPlugin);
    try app.resources.insert(window_sdl3.WindowConfig, .{
        .title = "Zengy Plugin Tools",
        .width = 1280,
        .height = 720,
        .resizable = true,
    });
    try app.scheduler.addSystem(.{ .name = "plugin_tools.ui_update", .stage = .update, .run = updateUi });
    try app.scheduler.addSystem(.{ .name = "plugin_tools.ui_render", .stage = .render_extract, .run = renderUi });
    try app.initialize();

    const input_entry = try app.services.getService("engine.input", 1);
    const input: *window.InputService = @ptrCast(@alignCast(@constCast(input_entry.api_ptr)));
    const gfx_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(gfx_entry.api_ptr)));
    const tree_entry = try app.services.getService("engine.ui.tree", 1);
    const tree: *ui_core.UiTree = @ptrCast(@alignCast(@constCast(tree_entry.api_ptr)));

    var plugin_ui = try plugin.buildRuntimeUi(allocator, &app, tree);

    const px = window_sdl3.pixelSize(&app);
    const width: u32 = if (px) |p| p.width else 1280;
    const height: u32 = if (px) |p| p.height else 720;
    const target = try gfx.createSurface(1, width, height);
    try app.resources.insert(UiState, .{
        .app = &app,
        .gfx = gfx,
        .input = input,
        .tree = tree,
        .target = target,
        .commands = .empty,
    });
    const state = app.resources.get(UiState).?;
    defer state.commands.deinit(allocator);
    _ = try app.events.subscribe(9401, "ui.action", plugin.UiController.onAction, &plugin_ui);
    try window_sdl3.runVisualLoop(&app);
    std.debug.print("[plugin-tools] closed after {d} frames\n", .{app.diagnostics.frame_count});
}
