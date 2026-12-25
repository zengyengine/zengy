const std = @import("std");
const engine = @import("engine");
const window = @import("window_sdl3");
const sdl = @import("sdl3_c");
const game = @import("game.zig");
const audio = @import("audio");
const session = @import("session.zig");
const Hotbar = @import("hotbar.zig").Hotbar;
const Player = game.Player;

fn draw(renderer: *sdl.SDL_Renderer, player: Player, inventory: game.Inventory, hotbar: *Hotbar, smoke: bool) !void {
    if (!sdl.SDL_SetRenderDrawColor(renderer, 26, 42, 44, 255) or !sdl.SDL_RenderClear(renderer)) return error.DrawFailed;
    if (!sdl.SDL_SetRenderDrawColor(renderer, 42, 67, 65, 255)) return error.DrawFailed;
    for (0..20) |column| {
        const x: f32 = @floatFromInt(column * 32);
        if (!sdl.SDL_RenderLine(renderer, x, 28, x, 360)) return error.DrawFailed;
    }
    for (0..11) |row| {
        const y: f32 = @floatFromInt(28 + row * 32);
        if (!sdl.SDL_RenderLine(renderer, 0, y, 640, y)) return error.DrawFailed;
    }
    const rect = sdl.SDL_FRect{ .x = player.x, .y = player.y, .w = 16, .h = 16 };
    if (!sdl.SDL_SetRenderDrawColor(renderer, 246, 201, 114, 255) or !sdl.SDL_RenderFillRect(renderer, &rect)) return error.DrawFailed;
    if (!sdl.SDL_RenderDebugText(renderer, 12, 10, "WASD / arrows: move    I: inventory    Esc: quit")) return error.DrawFailed;
    for (inventory.session.planted, 0..) |count, index| {
        const bed = sdl.SDL_FRect{ .x = @floatFromInt(96 + index * 128), .y = 238, .w = 92, .h = 44 };
        const green: u8 = if (count > 0) 160 else 80;
        if (!sdl.SDL_SetRenderDrawColor(renderer, 92, green, 72, 255) or !sdl.SDL_RenderFillRect(renderer, &bed)) return error.DrawFailed;
        var buffer: [40]u8 = undefined;
        const label = try std.fmt.bufPrintSentinel(&buffer, "Bed {d}: {d}", .{ index + 1, count }, 0);
        if (!sdl.SDL_SetRenderDrawColor(renderer, 235, 237, 220, 255) or !sdl.SDL_RenderDebugText(renderer, bed.x + 6, bed.y + 18, label.ptr)) return error.DrawFailed;
    }
    var status: [64]u8 = undefined;
    const day = try std.fmt.bufPrintSentinel(&status, "Day {d}    N: next day    F5: save    F9: load", .{inventory.session.day}, 0);
    if (!sdl.SDL_RenderDebugText(renderer, 12, 344, day.ptr)) return error.DrawFailed;
    if (inventory.open) {
        try hotbar.refresh(inventory.session.seeds);
        for (&hotbar.labels, 0..) |*label, index| {
            const y: f32 = @floatFromInt(44 + index * 14);
            if (!sdl.SDL_RenderDebugText(renderer, 24, y, @ptrCast(label))) return error.DrawFailed;
            if (inventory.selected == index and !sdl.SDL_RenderDebugText(renderer, 12, y, ">")) return error.DrawFailed;
        }
        if (!sdl.SDL_RenderDebugText(renderer, 12, 96, "Right: select    Space: use seed")) return error.DrawFailed;
    }
    if (smoke) {
        var width: c_int = 0;
        var height: c_int = 0;
        if (!sdl.SDL_GetCurrentRenderOutputSize(renderer, &width, &height)) return error.ReadbackFailed;
        const center = sdl.SDL_Rect{ .x = @divTrunc(width, 2), .y = @divTrunc(height, 2), .w = 1, .h = 1 };
        const sample = sdl.SDL_RenderReadPixels(renderer, &center) orelse return error.ReadbackFailed;
        defer sdl.SDL_DestroySurface(sample);
        var pixel: [4]u8 = undefined;
        if (!sdl.SDL_ReadSurfacePixel(sample, 0, 0, &pixel[0], &pixel[1], &pixel[2], &pixel[3])) return error.ReadbackFailed;
        if (!std.mem.eql(u8, pixel[0..3], &.{ 246, 201, 114 })) return error.PlayerPixelMismatch;
    }
    if (!sdl.SDL_RenderPresent(renderer)) return error.PresentFailed;
}

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    const smoke = if (args.next()) |arg| std.mem.eql(u8, arg, "--smoke") else false;

    var app = engine.App.init(init.gpa, .{});
    defer app.deinit();
    try app.registerModule(window.module());
    try app.resources.insert(window.WindowConfig, .{ .title = "My Game", .width = 960, .height = 540, .close_on_escape = true });
    try app.registerModule(audio.module());
    try app.registerModule(@import("audio_sdl3").module());
    try app.registerModule(@import("input").module());
    try app.registerModule(@import("input_sdl3").module());
    try app.resources.insert(game.Controls, try game.Controls.init());
    try app.resources.insert(game.Inventory, .{});
    try app.scheduler.addSystem(.{ .name = "starter.gameplay", .stage = .update, .run = game.update });
    try app.initialize();
    defer app.shutdown();
    const native = window.sdlWindowOpaque(&app) orelse return error.MissingWindow;
    const renderer = sdl.SDL_CreateRenderer(@ptrCast(@alignCast(native)), null) orelse return error.RendererUnavailable;
    defer sdl.SDL_DestroyRenderer(renderer);
    if (!sdl.SDL_SetRenderLogicalPresentation(renderer, 640, 360, sdl.SDL_LOGICAL_PRESENTATION_LETTERBOX)) return error.ViewportFailed;

    const service = try app.services.getService("engine.input", 1);
    try app.resources.insert(game.Keyboard, .{ .device = @ptrCast(@alignCast(service.api_ptr)) });
    const sounds = app.resources.get(audio.AudioService).?;
    const water = try sounds.loadFromBytes(@embedFile("watering.wav"), .wav);
    defer _ = sounds.unloadSource(water);
    const listener = try app.world.spawn();
    try app.world.set(listener, audio.SpatialListener, .{ .position = .{ 0, 0, 0 } });
    const entity = try app.world.spawn();
    try app.world.set(entity, Player, .{});
    var hotbar = Hotbar.init(init.gpa);
    defer hotbar.deinit();
    var previous = sdl.SDL_GetTicks();
    while (!app.should_quit) {
        window.pollEvents(&app);
        if (window.closeRequested(&app)) break;
        const now = sdl.SDL_GetTicks();
        const dt = @as(f32, @floatFromInt(@min(now - previous, 100))) / 1000;
        previous = now;
        try app.tick(dt);
        const inventory = app.resources.get(game.Inventory).?;
        if (inventory.watered) {
            inventory.watered = false;
            const sound = try app.world.spawn();
            try app.world.set(sound, audio.AudioPlayer, .{
                .source = water,
                .position = .{ @as(f32, @floatFromInt(inventory.selected)) * 3 - 3, 0, 0 },
                .settings = .{ .volume = 0.5, .spatial = true, .mode = .despawn },
            });
        }
        if (inventory.save_requested) {
            inventory.save_requested = false;
            session.save(init.gpa, init.io, "saves", inventory.session) catch |err|
                std.log.warn("Could not save garden: {s}", .{@errorName(err)});
        }
        if (inventory.load_requested) {
            inventory.load_requested = false;
            if (session.load(init.gpa, init.io, "saves")) |restored| {
                inventory.session = restored;
            } else |err| std.log.warn("Could not load garden: {s}", .{@errorName(err)});
        }
        try draw(renderer, app.world.getConst(entity, Player).?.*, inventory.*, &hotbar, smoke);
        if (smoke) break;
        const spent = sdl.SDL_GetTicks() - now;
        if (spent < 16) sdl.SDL_Delay(@intCast(16 - spent));
    }
}
