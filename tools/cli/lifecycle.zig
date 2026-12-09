//! Shared project lifecycle commands. Never invoke a shell with user arguments.
const std = @import("std");
const project = @import("project.zig");
const process = @import("process.zig");
const catalog = @import("catalog.zig");

const Context = enum { game, package, legacy_plugin, none };

fn context(allocator: std.mem.Allocator, io: std.Io) !Context {
    if ((try project.managedProfile(allocator, io)) != null) return .game;
    if (process.cwdFileExists(io, "zengy.toml")) return .package;
    if (process.cwdFileExists(io, "zengy.plugin.toml")) return .legacy_plugin;
    return .none;
}

fn equals(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn printHelp() void {
    std.debug.print(
        \\Zengy project CLI
        \\  new <name> [-T zeng|edge] [--ai]    Create a managed game
        \\  add <source> | remove <name> | update <name> [owner/repo@ref] | install
        \\                              Manage game and managed static/UI package dependencies
        \\  build [--release]           Build a game or package
        \\  check [--release]           Compile a managed game without installing
        \\  test [--release]            Run game or package Zig tests
        \\  fmt [--check]               Format project src/ and build.zig
        \\  info | tree                 Inspect the project and managed game pins
        \\  clean                       Remove project Zig build outputs and local Zig cache
        \\  sdk info|use <source>       Inspect or select a compatible managed game SDK
        \\  run [--headless --ticks N]   Run the game
        \\  export [--output NAME]      Export a host-platform runtime directory
        \\  package new <name> [--kind static|native|ui-frontend] [--ai]
        \\  ai list|install|update|status  Manage offline AI guidance; install/update accept --skill NAME
        \\  package pack               Archive clean committed package source
        \\  package publish --repo OWNER/REPO --dry-run|--confirm
        \\  plugin <action>             Existing plugin author tools
        \\  doctor | packages | list-official | test-scenario | compose
        \\  --version | --help
        \\
    , .{});
}

/// Only the shared commands are handled here; existing dispatch remains authoritative.
pub fn dispatch(init: std.process.Init, args: anytype, command: []const u8) !bool {
    if (equals(command, "--help") or equals(command, "-h") or equals(command, "help")) {
        if (args.next() != null) return error.InvalidCommandArguments;
        printHelp();
        return true;
    }
    if (equals(command, "--version") or equals(command, "version")) {
        if (args.next() != null) return error.InvalidCommandArguments;
        std.debug.print("zengy {s}\n", .{catalog.engine_version});
        return true;
    }
    const build = equals(command, "build");
    const check = equals(command, "check");
    const test_suite = equals(command, "test");
    const fmt = equals(command, "fmt");
    const info = equals(command, "info");
    const tree = equals(command, "tree");
    const clean = equals(command, "clean");
    if (!(build or check or test_suite or fmt or info or tree or clean)) return false;
    const allocator = init.gpa;
    const io = init.io;
    const ctx = try context(allocator, io);
    if (ctx == .none) return error.ZengyProjectRequired;
    if (clean) {
        if (args.next() != null) return error.InvalidCommandArguments;
        // Only fixed build paths are eligible; preserve lockfiles, source, plugins and user guidance.
        const cwd = std.Io.Dir.cwd();
        for ([_][]const u8{ "zig-out", ".zig-cache" }) |path| {
            const dir = cwd.openDir(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            dir.close(io);
            try cwd.deleteTree(io, path);
        }
        std.debug.print("Removed Zig build outputs; project metadata and package caches preserved.\n", .{});
        return true;
    }
    if (info or tree) {
        if (args.next() != null) return error.InvalidCommandArguments;
        if (ctx != .game) {
            if (tree) return error.ManagedDependencyTreeUnavailable;
            std.debug.print("Project: {s}\nSDK expected by CLI: {s}\n", .{ @tagName(ctx), catalog.engine_version });
            return true;
        }
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const lock = try catalog.readLock(arena.allocator(), io);
        const profile = (try project.managedProfile(allocator, io)).?;
        std.debug.print("Project: game ({s})\nSDK: {s}\nPackages: {d}\n", .{ profile, lock.sdk_version, lock.packages.len });
        for (lock.packages) |entry| {
            std.debug.print("  {s}@{s} [{s}] {s}\n", .{ entry.name, entry.version, if (entry.direct) "direct" else "transitive", entry.local_path orelse entry.repository orelse "zengyengine (official)" });
            if (tree) {
                if (entry.local_path == null) std.debug.print("    commit: {s}\n    hash: {s}\n", .{ entry.commit, entry.zig_hash });
                for (entry.dependencies orelse &.{}) |dependency| {
                    std.debug.print("    requires {s}@{s}\n", .{ dependency.name, dependency.version });
                }
            }
        }
        return true;
    }
    if (fmt) {
        const flag = args.next();
        if (flag) |value| {
            if (!equals(value, "--check") or args.next() != null) return error.InvalidCommandArguments;
            try process.runArgv(allocator, io, &.{ "zig", "fmt", "--check", "src", "build.zig" });
        } else try process.runArgv(allocator, io, &.{ "zig", "fmt", "src", "build.zig" });
        return true;
    }
    var optimize: []const u8 = "-Doptimize=Debug";
    if (args.next()) |flag| {
        if (!equals(flag, "--release") or args.next() != null) return error.InvalidCommandArguments;
        optimize = "-Doptimize=ReleaseSafe";
    }
    if (ctx == .game) {
        if (test_suite and !process.cwdFileExists(io, "src/game.zig")) {
            std.debug.print("Create src/game.zig with a register(app: *zengy.App) !void entrypoint to enable Zig game tests.\n", .{});
            return error.ManagedGameTestsUnavailable;
        }
        try project.buildManaged(allocator, io, (try project.managedProfile(allocator, io)).?, if (test_suite) "test" else if (check) "check" else "runtime", optimize, init.environ_map.get("ZENGY_WGPU_ROOT"), init.environ_map.get("ZENGY_SDL3_ROOT"));
    } else {
        if (test_suite and ctx == .package and @import("package_dependencies.zig").isManaged(io)) {
            // Native requirements are runtime artifacts, not Zig imports. Restore the
            // lock before tests so their exact plugin revisions are available locally.
            try @import("install.zig").restoreLocked(allocator, io);
        }
        if (check) {
            try process.runArgv(allocator, io, &.{ "zig", "build", "check", optimize });
            return true;
        }
        if (test_suite) {
            try process.runArgv(allocator, io, &.{ "zig", "build", "test", optimize });
        } else try process.runArgv(allocator, io, &.{ "zig", "build", optimize });
    }
    return true;
}
