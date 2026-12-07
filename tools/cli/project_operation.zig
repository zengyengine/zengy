//! Serialize cooperating managed-project CLI operations.
const std = @import("std");
pub const path = ".zengy/operation.lock";

pub fn acquire(io: std.Io) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, ".zengy");
    const file = cwd.createFile(io, path, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => {
            std.debug.print("Another Zengy operation is active (or was interrupted). Verify that no Zengy process is using this project before removing {s}.\n", .{path});
            return error.ProjectOperationBusy;
        },
        else => return err,
    };
    defer file.close(io);
    errdefer cwd.deleteFile(io, path) catch {};
    try file.writeStreamingAll(io, "Managed by zengy. Remove only after confirming the previous operation has ended.\n");
}

pub fn release(io: std.Io) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
        std.debug.print("Could not release project operation lock: {s}\n", .{@errorName(err)});
    };
}

pub fn requiresLock(command: []const u8) bool {
    for ([_][]const u8{ "add", "install", "i", "remove", "update", "compose", "run" }) |candidate| {
        if (std.mem.eql(u8, command, candidate)) return true;
    }
    return false;
}
