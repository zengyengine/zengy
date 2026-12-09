//! `zengy script typings`: asks the project's own runtime to write the editor-support files that
//! each selected scripting provider derives from the shared API registry. The CLI is language
//! neutral: providers decide what to generate, the runtime validates paths, and this command only
//! chooses the output directory.
const std = @import("std");
const project = @import("project.zig");

pub fn dispatch(init: std.process.Init, args_it: anytype) !void {
    const allocator = init.gpa;
    const io = init.io;
    const sub = args_it.next() orelse {
        std.debug.print("Usage: zengy script typings [--output DIR]\n", .{});
        return error.InvalidScriptArguments;
    };
    if (!std.mem.eql(u8, sub, "typings")) {
        std.debug.print("Unknown script command '{s}'. Usage: zengy script typings [--output DIR]\n", .{sub});
        return error.InvalidScriptArguments;
    }
    var output: []const u8 = "typings";
    var output_seen = false;
    while (args_it.next()) |arg| {
        if (!std.mem.eql(u8, arg, "--output") or output_seen) return error.InvalidScriptArguments;
        output_seen = true;
        output = args_it.next() orelse return error.InvalidScriptArguments;
    }
    if (!isSafeRelativeDir(output)) {
        std.debug.print("--output must be a relative directory inside the project.\n", .{});
        return error.InvalidScriptArguments;
    }
    const profile = (try project.managedProfile(allocator, io)) orelse {
        std.debug.print("zengy script typings requires a managed project (the selected providers are compiled into its runtime).\n", .{});
        return error.ManagedProjectRequired;
    };
    try project.buildManaged(allocator, io, profile, "runtime", "-Doptimize=ReleaseSafe", init.environ_map.get("ZENGY_WGPU_ROOT"), init.environ_map.get("ZENGY_SDL3_ROOT"));
    const exe = if (@import("builtin").os.tag == .windows) "zig-out/bin/zengy-runtime.exe" else "./zig-out/bin/zengy-runtime";
    try @import("process.zig").runArgv(allocator, io, &.{ exe, "--emit-typings", output });
}

fn isSafeRelativeDir(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, ':') != null) return false;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return count != 0;
}
