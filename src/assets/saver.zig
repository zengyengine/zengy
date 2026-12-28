//! Runtime asset save: serializer, destination, and replace policy stay separate.
//!
//! `save` writes through a temporary sibling and replaces the destination only after the bytes are
//! complete. A failed write leaves the previous file in place.

const std = @import("std");

/// Where the serialized bytes go.
pub const Destination = struct {
    io: std.Io,
    path: []const u8,
};

/// Whether an existing destination may be replaced.
pub const ReplacePolicy = enum {
    /// Replace the destination after a complete write.
    replace,
    /// Fail with `error.DestinationExists` when the destination is already present.
    keep_existing,
};

/// Produces the bytes to store. The returned slice is owned by `allocator`.
pub const SerializeFn = *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]u8;

/// Serializes into memory. The caller owns the returned bytes.
/// A serializer failure leaves no destination to roll back.
pub fn saveMemory(
    allocator: std.mem.Allocator,
    serialize: SerializeFn,
    serialize_ctx: ?*anyopaque,
) ![]u8 {
    return serialize(serialize_ctx, allocator);
}

/// Serializes, then writes `destination` according to `policy`.
///
/// Errors: `DestinationExists`, `OutOfMemory`, and any serializer or filesystem error. A failure after
/// the temporary file is created removes that temporary file and does not replace the destination.
pub fn save(
    allocator: std.mem.Allocator,
    serialize: SerializeFn,
    serialize_ctx: ?*anyopaque,
    destination: Destination,
    policy: ReplacePolicy,
) !void {
    if (policy == .keep_existing) {
        std.Io.Dir.cwd().access(destination.io, destination.path, .{}) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        if (std.Io.Dir.cwd().access(destination.io, destination.path, .{})) |_| {
            return error.DestinationExists;
        } else |_| {}
    }
    const bytes = try serialize(serialize_ctx, allocator);
    defer allocator.free(bytes);
    try writeAtomically(destination.io, destination.path, bytes, policy == .replace);
}

fn writeAtomically(io: std.Io, path: []const u8, bytes: []const u8, replace: bool) !void {
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    var atomic_file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = replace });
    defer atomic_file.deinit(io);
    try atomic_file.file.writeStreamingAll(io, bytes);
    try atomic_file.file.sync(io);
    try atomic_file.replace(io);
}
