//! Project-local SDK selection. Version migration and native provider rebinding are separate operations.
const std = @import("std");
const project = @import("project.zig");
const catalog = @import("catalog.zig");
const commands = @import("plugin_commands.zig");
const operation = @import("project_operation.zig");
const process = @import("process.zig");

fn bundledSource() ![]const u8 {
    const source = @import("cli_config").sdk_source;
    const prefix = "https://github.com/zengyengine/zengy/archive/";
    const suffix = ".tar.gz";
    if (!std.mem.startsWith(u8, source, prefix) or !std.mem.endsWith(u8, source, suffix) or source.len != prefix.len + 40 + suffix.len) {
        std.debug.print("This CLI has no embedded immutable official SDK archive; use a compatible local checkout or a released CLI.\n", .{});
        return error.MissingImmutableSdkSource;
    }
    for (source[prefix.len .. source.len - suffix.len]) |c| {
        if (!std.ascii.isHex(c)) return error.MissingImmutableSdkSource;
    }
    return source;
}

fn switchSource(init: std.process.Init, profile: []const u8, requested: []const u8) !void {
    const io = init.io;
    const a = init.gpa;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const lock = try catalog.readLock(alloc, io);
    // Until dependency re-resolution and native rebuild are integrated, never
    // silently keep old package SDK pins across an SDK source switch.
    if (lock.packages.len != 0) {
        std.debug.print("SDK source switching currently requires an empty package lock. Remove/re-add packages explicitly after switching.\n", .{});
        return error.SdkSwitchRequiresEmptyPackageLock;
    }
    const current = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", alloc, .limited(2 * 1024 * 1024));
    const official = std.mem.eql(u8, requested, catalog.engine_version) or std.mem.eql(u8, requested, "bundled");
    const source = if (official) try bundledSource() else requested;
    if (!official) {
        const path = try std.fs.path.join(alloc, &.{ source, "build.zig.zon" });
        const candidate = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(2 * 1024 * 1024));
        if (!try commands.rootVersionMatches(alloc, candidate, lock.sdk_version)) {
            std.debug.print("SDK version must match the project's exact version {s}; version migration is not implemented.\n", .{lock.sdk_version});
            return error.IncompatibleSdkVersion;
        }
    }
    const without_sdk = try commands.removeDependencyField(alloc, current, "zengy");
    try commands.writeZonAtomically(io, "build.zig.zon", without_sdk);
    if (official) {
        try process.runArgv(a, io, &.{ "zig", "fetch", "--save-exact=zengy", source });
    } else try commands.installEngineDependency(a, io, source, ".");
    const changed = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", alloc, .limited(2 * 1024 * 1024));
    _ = try commands.dependencyDeclaration(alloc, changed, "zengy");
    // Compile against the selected source before committing the metadata change.
    try project.buildManaged(a, io, profile, "check", "-Doptimize=Debug", init.environ_map.get("ZENGY_WGPU_ROOT"), init.environ_map.get("ZENGY_SDL3_ROOT"));
    std.debug.print("SDK source selected and compile-checked: {s}\n", .{source});
}

/// Inspect the selected dependency or transactionally switch a managed game SDK source.
pub fn dispatch(init: std.process.Init, args: anytype) !void {
    const action = args.next() orelse return error.MissingSdkAction;
    const a = init.gpa;
    const io = init.io;
    const profile = try project.managedProfile(a, io);
    if (std.mem.eql(u8, action, "info")) {
        if (args.next() != null) return error.InvalidSdkArguments;
        if (profile == null and !process.cwdFileExists(io, "zengy.toml") and !process.cwdFileExists(io, "zengy.plugin.toml")) return error.ZengyProjectRequired;
        const zon = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", a, .limited(2 * 1024 * 1024));
        defer a.free(zon);
        std.debug.print("CLI SDK version: {s}\nSelected Zig dependency:\n{s}\n", .{ catalog.engine_version, try commands.dependencyDeclaration(a, zon, "zengy") });
        return;
    }
    if (!std.mem.eql(u8, action, "use")) return error.UnknownSdkAction;
    const requested = args.next() orelse return error.MissingSdkSource;
    if (args.next() != null) return error.InvalidSdkArguments;
    const selected_profile = profile orelse return error.ManagedGameRequired;
    try operation.acquire(io);
    defer operation.release(io);
    try operation.recover(a, io);
    try operation.begin(a, io);
    switchSource(init, selected_profile, requested) catch |err| {
        try operation.recover(a, io);
        return err;
    };
    try operation.commit(io);
}
