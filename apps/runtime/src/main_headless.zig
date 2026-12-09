//! Headless-only entrypoint for the runtime; this file has no native provider imports.

const std = @import("std");
const runtime_shared = @import("runtime_shared.zig");
const zengy = @import("zengy");

/// Runs a game manifest in headless-only builds.
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var headless_ticks: u64 = 60;
    var parallel = false;
    var typings_dir: ?[]const u8 = null;

    var args_it = try init.minimal.args.iterateAllocator(allocator);
    defer args_it.deinit();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--parallel")) {
            parallel = true;
        } else if (std.mem.eql(u8, arg, "--emit-typings")) {
            typings_dir = args_it.next() orelse return error.MissingTypingsDirectory;
        } else if (std.mem.eql(u8, arg, "--ticks")) {
            if (args_it.next()) |value| headless_ticks = std.fmt.parseInt(u64, value, 10) catch 60;
        }
    }

    const manifest_bytes = try runtime_shared.readFileCwd(allocator, io, "game.toml");
    defer allocator.free(manifest_bytes);
    var manifest = try zengy.serialization.toml.TomlService.parseGameManifest(allocator, manifest_bytes);
    defer manifest.deinit(allocator);

    if (typings_dir) |dir| return runtime_shared.emitTypings(allocator, io, &manifest, dir);
    if (!std.mem.eql(u8, manifest.mode, "headless")) {
        std.debug.print("[zengy-runtime] this binary was built with the headless profile, but game.toml requests mode '{s}'. Rebuild with -Dzengy-profile=desktop to run a visual game.\n", .{manifest.mode});
        return error.DesktopManifestUnsupported;
    }
    try runtime_shared.runHeadless(allocator, io, &manifest, headless_ticks, parallel);
}
