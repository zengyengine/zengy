//! Native Window & Input Provider backed by SDL 3.4.20 (`official.window.sdl3`).
//!
//! Visual counterpart of `official.window` (headless). It provides the same
//! `engine.window/1` and `engine.input/1` capabilities, using the same
//! `WindowService` / `InputService` types, so existing consumers keep working.
//!
//! Only one of `official.window` and `official.window.sdl3` may be registered in an App
//! (both are exclusive providers).
//!
//! Design:
//! - SDL is linked only by this package. `src/core/` does not import SDL.
//! - The main window is created at module build from an optional `WindowConfig` resource.
//! - `pollEvents` drains SDL's queue once per frame and feeds `InputService` and
//!   `WindowService` (close requests, resizes), which also post `EventBus` events.
//! - `runVisualLoop` owns the OS loop: poll -> tick -> frame pacing, until the window closes.

const std = @import("std");
const engine = @import("engine");
const window = @import("window");
const c = @import("sdl3_c");

pub const MODULE_OWNER_ID: u64 = 2011;
pub const PROVIDER_ID = "official.window.sdl3";

/// Optional resource inserted before `app.initialize()` to customise the main window.
pub const WindowConfig = struct {
    title: []const u8 = "Zengy",
    width: u32 = 1280,
    height: u32 = 720,
    resizable: bool = true,
    metal_view: bool = false,
    /// Whether pressing Escape requests a close, as a small demo wants. Off by default: applications use Escape
    /// for menus and dialogs, and quit through `requestClose` or `App.quit`.
    close_on_escape: bool = false,
    /// Frame rate limit of `runVisualLoop`, or null to follow the display. The limit applies on top of vsync, so
    /// one above the refresh rate has no effect while a renderer presents. Must be positive and finite.
    max_fps: ?f32 = null,
};

/// Upper bound for a single frame's dt, so a stall (drag, breakpoint) does not explode physics.
const MAX_FRAME_DT: f64 = 0.25;

const SdlState = struct {
    window_svc: window.WindowService,
    input_svc: window.InputService,
    sdl_window: *c.SDL_Window,
    handle: window.WindowHandle,
    pixel_w: u32,
    pixel_h: u32,
    dpi_scale: f32,
    owns_sdl: bool,
    close_on_escape: bool,
    max_fps: ?f32,
    /// Refresh rate of the window's display; 0 when unknown.
    refresh_hz: f32,
    applied_text_input_area: ?window.TextInputArea = null,
    applied_cursor: window.CursorShape = .default,
    cursors: [std.enums.values(window.CursorShape).len]?*c.SDL_Cursor = @splat(null),
    relative_mouse: bool = false,
};

/// Maps SDL mouse button indices (1 left, 2 middle, 3 right) to `window.MouseButton`.
pub fn mapMouseButton(sdl_button: u8) ?window.MouseButton {
    return switch (sdl_button) {
        c.SDL_BUTTON_LEFT => .left,
        c.SDL_BUTTON_RIGHT => .right,
        c.SDL_BUTTON_MIDDLE => .middle,
        else => null,
    };
}

/// Keyboard codes exposed to `InputService` are physical scancodes (0..255).
/// Keys outside that range are ignored by the current `InputService` table.
pub fn mapScancode(scancode: c.SDL_Scancode) ?u8 {
    const raw: u32 = @intCast(scancode);
    if (raw >= 256) return null;
    return @intCast(raw);
}

fn sdlError(prefix: []const u8) error{SdlFailure} {
    std.log.err("{s}: {s}", .{ prefix, std.mem.span(c.SDL_GetError()) });
    return error.SdlFailure;
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const cfg: WindowConfig = if (app.resources.get(WindowConfig)) |p| p.* else .{};

    // SDL subsystems are ref-counted: only release the video subsystem if this module initialised it.
    const owns_sdl = c.SDL_WasInit(c.SDL_INIT_VIDEO) == 0;
    if (owns_sdl and !c.SDL_InitSubSystem(c.SDL_INIT_VIDEO)) return sdlError("SDL_InitSubSystem failed");
    var owns_sdl_locally = owns_sdl;
    errdefer if (owns_sdl_locally) c.SDL_QuitSubSystem(c.SDL_INIT_VIDEO);

    var flags: c.SDL_WindowFlags = c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
    if (cfg.resizable) flags |= c.SDL_WINDOW_RESIZABLE;
    if (cfg.metal_view and @import("builtin").os.tag == .macos) flags |= c.SDL_WINDOW_METAL;

    var title_buf: [256]u8 = undefined;
    const title_len = @min(cfg.title.len, title_buf.len - 1);
    @memcpy(title_buf[0..title_len], cfg.title[0..title_len]);
    title_buf[title_len] = 0;

    const sdl_window = c.SDL_CreateWindow(&title_buf, @intCast(cfg.width), @intCast(cfg.height), flags) orelse {
        return sdlError("SDL_CreateWindow failed");
    };
    var owns_window_locally = true;
    errdefer if (owns_window_locally) c.SDL_DestroyWindow(sdl_window);

    var window_svc = window.WindowService.init(app.allocator, &app.events);
    var owns_window_svc_locally = true;
    errdefer if (owns_window_svc_locally) window_svc.deinit();
    const handle = try window_svc.createWindow(.{
        .title = cfg.title,
        .width = cfg.width,
        .height = cfg.height,
        .dpi_scale = c.SDL_GetWindowDisplayScale(sdl_window),
    });

    _ = c.SDL_StartTextInput(sdl_window);

    try app.resources.insert(SdlState, .{
        .window_svc = window_svc,
        .input_svc = .{},
        .sdl_window = sdl_window,
        .handle = handle,
        .pixel_w = cfg.width,
        .pixel_h = cfg.height,
        .dpi_scale = c.SDL_GetWindowDisplayScale(sdl_window),
        .owns_sdl = owns_sdl,
        .close_on_escape = cfg.close_on_escape,
        .max_fps = cfg.max_fps,
        .refresh_hz = displayRefreshHz(sdl_window),
    });

    // Resource insertion commits ownership to SdlState. From here on a failed
    // service registration is handled by the module rollback hook via stopModule.
    owns_window_svc_locally = false;
    owns_window_locally = false;
    owns_sdl_locally = false;

    const state = app.resources.get(SdlState).?;
    try app.resources.insert(window.InputServiceResource, .{ .service = &state.input_svc });
    state.window_svc.setClipboardVTable(.{
        .get_text = sdlGetClipboard,
        .set_text = sdlSetClipboard,
    });
    try app.services.register(.{
        .capability = "engine.window",
        .major_version = 1,
        .provider_id = PROVIDER_ID,
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = &state.window_svc,
        .api_size = @sizeOf(window.WindowService),
    });
    try app.services.register(.{
        .capability = "engine.input",
        .major_version = 1,
        .provider_id = PROVIDER_ID,
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = &state.input_svc,
        .api_size = @sizeOf(window.InputService),
    });

    refreshPixelSize(state);
}

fn sdlGetClipboard(ctx: ?*anyopaque, allocator: std.mem.Allocator) ?[]u8 {
    _ = ctx;
    const raw = c.SDL_GetClipboardText() orelse return null;
    defer c.SDL_free(raw);
    const span = std.mem.span(raw);
    return allocator.dupe(u8, span) catch null;
}

fn sdlSetClipboard(ctx: ?*anyopaque, text: []const u8) void {
    _ = ctx;
    var stack_buf: [1024]u8 = undefined;
    if (text.len < stack_buf.len) {
        @memcpy(stack_buf[0..text.len], text);
        stack_buf[text.len] = 0;
        _ = c.SDL_SetClipboardText(&stack_buf);
        return;
    }
    const z = std.heap.c_allocator.alloc(u8, text.len + 1) catch return;
    defer std.heap.c_allocator.free(z);
    @memcpy(z[0..text.len], text);
    z[text.len] = 0;
    _ = c.SDL_SetClipboardText(@ptrCast(z.ptr));
}

fn syncModifiers(state: *SdlState, sdl_mod: c.SDL_Keymod) void {
    state.input_svc.injectModifiers(.{
        .shift = (sdl_mod & c.SDL_KMOD_SHIFT) != 0,
        .ctrl = (sdl_mod & c.SDL_KMOD_CTRL) != 0,
        .alt = (sdl_mod & c.SDL_KMOD_ALT) != 0,
        .super = (sdl_mod & c.SDL_KMOD_GUI) != 0,
    });
}

fn applyRequestedCursor(state: *SdlState) void {
    const desired = state.input_svc.requested_cursor;
    if (desired == state.applied_cursor) return;
    state.applied_cursor = desired;

    const idx = @backingInt(desired);
    if (state.cursors[idx] == null) {
        const sys_id: c.SDL_SystemCursor = switch (desired) {
            .default => c.SDL_SYSTEM_CURSOR_DEFAULT,
            .pointer => c.SDL_SYSTEM_CURSOR_POINTER,
            .text => c.SDL_SYSTEM_CURSOR_TEXT,
            .ew_resize => c.SDL_SYSTEM_CURSOR_EW_RESIZE,
            .nwse_resize => c.SDL_SYSTEM_CURSOR_NWSE_RESIZE,
            .ns_resize => c.SDL_SYSTEM_CURSOR_NS_RESIZE,
            .grab => c.SDL_SYSTEM_CURSOR_MOVE,
            .crosshair => c.SDL_SYSTEM_CURSOR_CROSSHAIR,
        };
        state.cursors[idx] = c.SDL_CreateSystemCursor(sys_id);
    }
    if (state.cursors[idx]) |cur| {
        _ = c.SDL_SetCursor(cur);
    }
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(window.InputServiceResource);
    if (app.resources.get(SdlState)) |state| {
        for (state.cursors) |maybe_cur| {
            if (maybe_cur) |cur| c.SDL_DestroyCursor(cur);
        }
        _ = state.window_svc.destroyWindow(state.handle);
        state.window_svc.deinit();
        c.SDL_DestroyWindow(state.sdl_window);
        if (state.owns_sdl) c.SDL_QuitSubSystem(c.SDL_INIT_VIDEO);
        _ = app.resources.remove(SdlState);
    }
}

/// Reads the window size in physical pixels and DPI scale from SDL.
fn refreshPixelSize(state: *SdlState) void {
    var w: c_int = 0;
    var h: c_int = 0;
    if (c.SDL_GetWindowSizeInPixels(state.sdl_window, &w, &h)) {
        state.pixel_w = @intCast(w);
        state.pixel_h = @intCast(h);
    }
    state.dpi_scale = c.SDL_GetWindowDisplayScale(state.sdl_window);
}

fn displayRefreshHz(sdl_window: *c.SDL_Window) f32 {
    const mode = c.SDL_GetCurrentDisplayMode(c.SDL_GetDisplayForWindow(sdl_window)) orelse return 0;
    return mode.*.refresh_rate;
}

/// Returns an opaque pointer to the underlying `SDL_Window` for sibling native backends
/// (such as `official.graphics.wgpu`) without leaking SDL types into public engine contracts.
pub fn sdlWindowOpaque(app: *engine.App) ?*anyopaque {
    const state = app.resources.get(SdlState) orelse return null;
    return @ptrCast(state.sdl_window);
}

/// Returns true if the main window is currently minimized or has zero pixel extent.
pub fn isMinimized(app: *engine.App) bool {
    const state = app.resources.get(SdlState) orelse return false;
    if ((c.SDL_GetWindowFlags(state.sdl_window) & c.SDL_WINDOW_MINIMIZED) != 0) return true;
    return state.pixel_w == 0 or state.pixel_h == 0;
}

/// Returns the window's current size in physical pixels (for render targets) and its DPI scale.
pub fn pixelSize(app: *engine.App) ?struct { width: u32, height: u32, dpi_scale: f32 } {
    const state = app.resources.get(SdlState) orelse return null;
    return .{ .width = state.pixel_w, .height = state.pixel_h, .dpi_scale = state.dpi_scale };
}

/// Converts SDL window coordinates to the logical UI space used by layout and renderers.
///
/// Renderers draw logical units multiplied by `dpi_scale` (SDL display scale) and UI layout uses
/// `pixels / dpi_scale`, so the pointer must live in that same space. SDL reports window coordinates:
/// pixels = coords * pixel_density, and display_scale = pixel_density * content_scale, hence
/// logical = coords * pixel_density / display_scale. Where density is 1.0 and the display scale is 1.5
/// (Windows at 150%), the raw coordinates would be 1.5x too large and hover/click would land on the
/// wrong widget.
fn mouseToLogical(state: *const SdlState, x: f32, y: f32) [2]f32 {
    const density = c.SDL_GetWindowPixelDensity(state.sdl_window);
    const scale = state.dpi_scale;
    if (density <= 0.0 or scale <= 0.0) return .{ x, y };
    const factor = density / scale;
    return .{ x * factor, y * factor };
}

/// Drains the SDL event queue for this frame and updates Input and Window services.
pub fn pollEvents(app: *engine.App) void {
    const state = app.resources.get(SdlState) orelse return;
    state.input_svc.beginFrame();

    var ev: c.SDL_Event = undefined;
    while (c.SDL_PollEvent(&ev)) {
        switch (ev.type) {
            c.SDL_EVENT_QUIT, c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => {
                _ = state.window_svc.requestClose(state.handle);
            },
            c.SDL_EVENT_WINDOW_RESIZED, c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED, c.SDL_EVENT_WINDOW_RESTORED => {
                var w: c_int = 0;
                var h: c_int = 0;
                if (c.SDL_GetWindowSize(state.sdl_window, &w, &h)) {
                    _ = state.window_svc.resize(state.handle, @intCast(w), @intCast(h));
                }
                refreshPixelSize(state);
            },
            c.SDL_EVENT_WINDOW_MINIMIZED => {
                refreshPixelSize(state);
            },
            c.SDL_EVENT_WINDOW_DISPLAY_CHANGED, c.SDL_EVENT_DISPLAY_CURRENT_MODE_CHANGED => {
                state.refresh_hz = displayRefreshHz(state.sdl_window);
            },
            c.SDL_EVENT_WINDOW_FOCUS_LOST => {
                state.input_svc.releaseAll();
            },
            c.SDL_EVENT_KEY_DOWN, c.SDL_EVENT_KEY_UP => {
                syncModifiers(state, ev.key.mod);
                const key = mapScancode(ev.key.scancode) orelse continue;
                if (ev.key.repeat) {
                    state.input_svc.injectKeyRepeat(key);
                    continue;
                }
                state.input_svc.injectKey(key, ev.key.down);
                if (state.close_on_escape and ev.key.down and ev.key.scancode == c.SDL_SCANCODE_ESCAPE) {
                    _ = state.window_svc.requestClose(state.handle);
                }
            },
            c.SDL_EVENT_MOUSE_MOTION => {
                if (state.relative_mouse) {
                    state.input_svc.mouse_delta_x += ev.motion.xrel;
                    state.input_svc.mouse_delta_y += ev.motion.yrel;
                } else {
                    const m = mouseToLogical(state, ev.motion.x, ev.motion.y);
                    state.input_svc.injectMouseMove(m[0], m[1]);
                }
            },
            c.SDL_EVENT_MOUSE_WHEEL => {
                state.input_svc.injectMouseWheel(ev.wheel.x, ev.wheel.y);
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP => {
                const m = mouseToLogical(state, ev.button.x, ev.button.y);
                state.input_svc.injectMouseMove(m[0], m[1]);
                const button = mapMouseButton(ev.button.button) orelse continue;
                state.input_svc.injectMouseButton(button, ev.button.down);
            },
            c.SDL_EVENT_TEXT_INPUT => {
                state.input_svc.injectText(std.mem.span(ev.text.text));
            },
            c.SDL_EVENT_TEXT_EDITING => {
                state.input_svc.injectTextEditing(std.mem.span(ev.edit.text), ev.edit.start, ev.edit.length);
            },
            else => {},
        }
    }
    syncModifiers(state, c.SDL_GetModState());
    applyTextInputArea(state);
}

fn applyTextInputArea(state: *SdlState) void {
    const area = state.input_svc.text_input_area;
    if (std.meta.eql(area, state.applied_text_input_area)) return;
    if (area) |value| {
        const rect = c.SDL_Rect{
            .x = value.x,
            .y = value.y,
            .w = @max(1, value.width),
            .h = @max(1, value.height),
        };
        if (!c.SDL_SetTextInputArea(state.sdl_window, &rect, value.cursor_x)) {
            std.log.warn("SDL_SetTextInputArea failed: {s}", .{std.mem.span(c.SDL_GetError())});
            return;
        }
    } else if (!c.SDL_SetTextInputArea(state.sdl_window, null, 0)) {
        std.log.warn("SDL_SetTextInputArea failed while clearing area: {s}", .{std.mem.span(c.SDL_GetError())});
        return;
    }
    state.applied_text_input_area = area;
}

/// Enables or disables relative mouse mode (hides and captures cursor for 3D camera look).
pub fn setRelativeMouseMode(app: *engine.App, enabled: bool) void {
    const state = app.resources.get(SdlState) orelse return;
    _ = c.SDL_SetWindowRelativeMouseMode(state.sdl_window, enabled);
    state.relative_mouse = enabled;
}

/// Requests a close from the application side (e.g. a "Quit" button).
pub fn requestClose(app: *engine.App) void {
    const state = app.resources.get(SdlState) orelse return;
    _ = state.window_svc.requestClose(state.handle);
}

/// Returns true once the main window has been asked to close.
pub fn closeRequested(app: *engine.App) bool {
    const state = app.resources.get(SdlState) orelse return true;
    return state.window_svc.shouldClose(state.handle);
}

/// Runs the visual application loop: initialize, then poll -> tick -> pace, until the window
/// is closed or `app.quit()` is called. Shuts the app down before returning.
///
/// A renderer that presents with vsync paces the loop at the refresh rate of the display. `WindowConfig.max_fps`
/// limits it further. When nothing blocks, for example without a renderer or while the window is occluded, the loop
/// waits on its own instead of using a whole CPU core; see `window.frame_pacing`.
pub fn runVisualLoop(app: *engine.App) !void {
    try app.initialize();

    var last = c.SDL_GetTicksNS();
    var pacer: window.frame_pacing.FramePacer = .init(last);

    while (!app.should_quit and !closeRequested(app)) {
        pollEvents(app);
        if (closeRequested(app)) break;

        if (isMinimized(app)) {
            c.SDL_Delay(50);
            last = c.SDL_GetTicksNS();
            pacer = .init(last);
            continue;
        }

        const now = c.SDL_GetTicksNS();
        const dt_ns = now - last;
        last = now;
        const dt = @min(@as(f64, @floatFromInt(dt_ns)) / std.time.ns_per_s, MAX_FRAME_DT);

        try app.tick(dt);
        if (app.resources.get(SdlState)) |st| {
            applyRequestedCursor(st);
        }

        const state = app.resources.get(SdlState) orelse break;
        const wait_ns = pacer.endFrame(c.SDL_GetTicksNS(), .{ .max_fps = state.max_fps, .refresh_hz = state.refresh_hz });
        // The precise delay spins for its last part, which only a rate that the application chose is worth.
        if (wait_ns > 0) {
            if (state.max_fps != null) c.SDL_DelayPrecise(wait_ns) else c.SDL_DelayNS(wait_ns);
        }
    }

    app.shutdown();
}

pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = PROVIDER_ID,
            .version = "0.2.0",
            .provides_capabilities = &.{ "engine.window/1", "engine.input/1" },
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}

/// Initializes `app` with a window on SDL's dummy video driver.
fn initTestApp(app: *engine.App, config: WindowConfig) !void {
    _ = c.SDL_SetHintWithPriority(c.SDL_HINT_VIDEO_DRIVER, "dummy", c.SDL_HINT_OVERRIDE);
    try app.registerModule(module());
    try app.resources.insert(WindowConfig, config);
    try app.initialize();
}

fn pushTestKey(scancode: c.SDL_Scancode, down: bool, repeat: bool) !void {
    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.key.type = if (down) c.SDL_EVENT_KEY_DOWN else c.SDL_EVENT_KEY_UP;
    ev.key.scancode = scancode;
    ev.key.down = down;
    ev.key.repeat = repeat;
    try std.testing.expect(c.SDL_PushEvent(&ev));
}

test "Escape reaches the application and closes the window only when configured" {
    for ([_]bool{ false, true }) |close_on_escape| {
        var app = engine.App.init(std.testing.allocator, .{});
        defer app.deinit();
        try initTestApp(&app, if (close_on_escape) .{ .close_on_escape = true } else .{});

        try pushTestKey(c.SDL_SCANCODE_ESCAPE, true, false);
        pollEvents(&app);
        try std.testing.expect(window.inputService(&app).?.wasKeyPressed(window.KeyCode.escape));
        try std.testing.expectEqual(close_on_escape, closeRequested(&app));
    }
}

test "runVisualLoop follows max_fps and waits when nothing presents" {
    const CloseAfter = struct {
        var frames: usize = 0;
        fn run(ctx: *engine.SystemContext) !void {
            frames += 1;
            const state = ctx.resources.get(SdlState).?;
            if (frames == 30) _ = state.window_svc.requestClose(state.handle);
        }
    };
    for ([_]struct { max_fps: ?f32, min_ms: u64, max_ms: u64 }{
        // The upper bound of the first case excludes a 60 Hz limit and leaves room for a busy machine.
        .{ .max_fps = 200, .min_ms = 140, .max_ms = 400 },
        .{ .max_fps = null, .min_ms = 100, .max_ms = 5000 },
    }) |case| {
        var app = engine.App.init(std.testing.allocator, .{});
        defer app.deinit();
        try app.scheduler.addSystem(.{ .name = "test.close", .stage = .update, .run = CloseAfter.run });
        try initTestApp(&app, .{ .max_fps = case.max_fps });
        CloseAfter.frames = 0;
        const start = c.SDL_GetTicksNS();
        try runVisualLoop(&app);
        const elapsed_ms = (c.SDL_GetTicksNS() - start) / std.time.ns_per_ms;
        try std.testing.expect(elapsed_ms >= case.min_ms);
        try std.testing.expect(elapsed_ms <= case.max_ms);
    }
}

test "key auto-repeat is not a press and stops when the window loses focus" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try initTestApp(&app, .{ .close_on_escape = true });
    const service = window.inputService(&app).?;

    try pushTestKey(c.SDL_SCANCODE_BACKSPACE, true, false);
    pollEvents(&app);
    try std.testing.expect(service.wasKeyPressed(window.KeyCode.backspace));

    try pushTestKey(c.SDL_SCANCODE_BACKSPACE, true, true);
    pollEvents(&app);
    try std.testing.expect(!service.wasKeyPressed(window.KeyCode.backspace));
    try std.testing.expect(service.wasKeyPressedOrRepeated(window.KeyCode.backspace));

    var ev: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    ev.type = c.SDL_EVENT_WINDOW_FOCUS_LOST;
    try std.testing.expect(c.SDL_PushEvent(&ev));
    try pushTestKey(c.SDL_SCANCODE_BACKSPACE, true, true);
    pollEvents(&app);
    try std.testing.expect(!service.isKeyDown(window.KeyCode.backspace));
    try std.testing.expect(!service.wasKeyPressedOrRepeated(window.KeyCode.backspace));
}
