const std = @import("std");
const engine = @import("engine");
const window = @import("window_sdl3");
const sdl = @import("sdl3_c");
const Player = @import("game.zig").Player;

fn draw(renderer: *sdl.SDL_Renderer, player: Player) !void {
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
    if (!sdl.SDL_RenderDebugText(renderer, 12, 10, "Zengy starter    WASD / arrows: move    Esc: quit")) return error.DrawFailed;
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
    try app.resources.insert(window.WindowConfig, .{ .title = "My Game", .width = 960, .height = 540 });
    try app.initialize();
    defer app.shutdown();
    const native = window.sdlWindowOpaque(&app) orelse return error.MissingWindow;
    const renderer = sdl.SDL_CreateRenderer(@ptrCast(@alignCast(native)), null) orelse return error.RendererUnavailable;
    defer sdl.SDL_DestroyRenderer(renderer);
    if (!sdl.SDL_SetRenderLogicalPresentation(renderer, 640, 360, sdl.SDL_LOGICAL_PRESENTATION_LETTERBOX)) return error.ViewportFailed;

    const entity = try app.world.spawn();
    try app.world.set(entity, Player, .{});
    var previous = sdl.SDL_GetTicks();
    while (!app.should_quit) {
        window.pollEvents(&app);
        if (window.closeRequested(&app)) break;
        const now = sdl.SDL_GetTicks();
        const dt = @as(f32, @floatFromInt(@min(now - previous, 100))) / 1000;
        previous = now;
        const keys = sdl.SDL_GetKeyboardState(null);
        const right = keys[sdl.SDL_SCANCODE_D] or keys[sdl.SDL_SCANCODE_RIGHT];
        const left = keys[sdl.SDL_SCANCODE_A] or keys[sdl.SDL_SCANCODE_LEFT];
        const down = keys[sdl.SDL_SCANCODE_S] or keys[sdl.SDL_SCANCODE_DOWN];
        const up = keys[sdl.SDL_SCANCODE_W] or keys[sdl.SDL_SCANCODE_UP];
        const player = app.world.get(entity, Player).?;
        player.move(axis(right, left), axis(down, up), dt);
        try app.tick(dt);
        try draw(renderer, app.world.getConst(entity, Player).?.*);
        if (smoke) break;
        const spent = sdl.SDL_GetTicks() - now;
        if (spent < 16) sdl.SDL_Delay(@intCast(16 - spent));
    }
}

fn axis(positive: bool, negative: bool) f32 {
    return @as(f32, @floatFromInt(@intFromBool(positive))) - @as(f32, @floatFromInt(@intFromBool(negative)));
}
