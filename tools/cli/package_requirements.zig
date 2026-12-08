//! Declare and verify package graph requirements without rewriting author-owned Zig code.
const std = @import("std");
const parser = @import("pkg_manifest.zig");
const install = @import("install.zig");
const operation = @import("project_operation.zig");

pub fn dispatch(init: std.process.Init, args: anytype) !void {
    const name = args.next() orelse return error.MissingPackageName;
    const version = args.next() orelse return error.MissingPackageVersion;
    const source = args.next() orelse "";
    if (args.next() != null) return error.InvalidPackageArguments;
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;
    try operation.acquire(io);
    defer operation.release(io);
    const cwd = std.Io.Dir.cwd();
    const original = try cwd.readFileAlloc(io, "zengy.toml", a, .limited(1024 * 1024));
    const manifest = try parser.parse(a, original);
    if (manifest.integration == null or manifest.version.len == 0 or !std.mem.eql(u8, manifest.engine, @import("catalog.zig").engine_version)) return error.InvalidManagedPackage;
    if (std.mem.eql(u8, manifest.name, name)) return error.PackageDependencyCycle;
    // Reject any characters that could introduce extra TOML fields.
    for ([_][]const u8{ name, version, source }) |value| {
        for (value) |c| if (c < 32 or c == 127 or c == '"' or c == '\\') return error.InvalidPackageArguments;
    }
    const resolved_source = if (source.len != 0 and !std.mem.startsWith(u8, source, "./") and !std.mem.startsWith(u8, source, "../")) blk: {
        const sources = @import("community_source.zig");
        const parsed = try sources.parse(a, source);
        const commit = try sources.resolveCommit(a, io, parsed);
        break :blk try std.fmt.allocPrint(a, "{s}@{s}", .{ parsed.repository, commit });
    } else source;
    const extra = if (resolved_source.len != 0) try std.fmt.allocPrint(a, "source = \"{s}\"\n", .{resolved_source}) else "";
    const updated = try std.fmt.allocPrint(a, "{s}\n[[requires]]\nname = \"{s}\"\nversion = \"{s}\"\n{s}", .{ original, name, version, extra });
    const checked = try parser.parse(a, updated);
    // Verify all direct edges together through one planner to catch shared conflicts.
    try install.validateRequirements(a, io, checked.requires, manifest.name);
    var file = try cwd.createFileAtomic(io, "zengy.toml", .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, updated);
    try file.replace(io);
    std.debug.print("Declared verified requirement {s}@{s}. Consumers resolve it automatically; author-owned standalone imports still require explicit wiring.\n", .{name,version});
}
