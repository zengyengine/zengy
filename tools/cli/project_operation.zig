//! Serialize cooperating managed-project CLI operations.
const std = @import("std");
pub const path = ".zengy/operation.lock";

pub fn acquire(io: std.Io) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.createDir(io, ".zengy", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const metadata = try cwd.openDir(io, ".zengy", .{ .follow_symlinks = false });
    defer metadata.close(io);
    const file = metadata.createFile(io, "operation.lock", .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => {
            std.debug.print("Another Zengy operation is active (or was interrupted). Verify that no Zengy process is using this project before removing {s}; the next managed operation will recover any pending transaction.\n", .{path});
            return error.ProjectOperationBusy;
        },
        else => return err,
    };
    defer file.close(io);
    errdefer metadata.deleteFile(io, "operation.lock") catch {};
    try file.writeStreamingAll(io, "Managed by zengy. Remove only after confirming the previous operation has ended.\n");
}

pub fn release(io: std.Io) void {
    const metadata = std.Io.Dir.cwd().openDir(io, ".zengy", .{ .follow_symlinks = false }) catch |err| {
        std.debug.print("Could not open project metadata to release lock: {s}\n", .{@errorName(err)});
        return;
    };
    defer metadata.close(io);
    metadata.deleteFile(io, "operation.lock") catch |err| {
        std.debug.print("Could not release project operation lock: {s}\n", .{@errorName(err)});
    };
}

pub fn requiresLock(command: []const u8) bool {
    for ([_][]const u8{ "add", "install", "i", "remove", "update", "compose", "run", "build", "check", "test", "fmt", "info", "tree", "clean", "export", "script" }) |candidate| {
        if (std.mem.eql(u8, command, candidate)) return true;
    }
    return false;
}

// A single atomic journal makes the pre-operation state recoverable even when
// the process terminates between publishing the Zig manifest and package lock.
pub const journal_path = ".zengy/transaction.json";
const max_journal_size = 64 * 1024 * 1024;
const Snapshot = struct {
    version: u32 = 1,
    build_zig: ?[]const u8,
    build_zon: ?[]const u8,
    package_lock: ?[]const u8,
    generated_build: ?[]const u8,
    generated_composition: ?[]const u8,
    author_manifest: ?[]const u8 = null,
    author_dependencies: ?[]const u8 = null,
    plugin_receipts: []const Receipt = &.{},
};

const Receipt = struct { path: []const u8, content: []const u8 };

const author_files = .{
    .{ "author_manifest", "zengy.toml" },
    .{ "author_dependencies", "src/zengy_dependencies.zig" },
};

const files = .{
    .{ "build_zig", "build.zig" },
    .{ "build_zon", "build.zig.zon" },
    .{ "package_lock", "zengy.lock.json" },
    .{ "generated_build", ".zengy/generated/packages.zig" },
    .{ "generated_composition", ".zengy/generated/composition.zig" },
};

fn readOptional(allocator: std.mem.Allocator, io: std.Io, name: []const u8) !?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, name, allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn writeAtomic(io: std.Io, name: []const u8, bytes: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn deleteIfPresent(io: std.Io, name: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn isReceipt(receipt_path: []const u8, kind: std.Io.File.Kind) bool {
    return kind == .file and std.mem.eql(u8, std.fs.path.basename(receipt_path), "entry.txt");
}

fn capturePluginReceipts(a: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir) ![]const Receipt {
    var root = cwd.openDir(io, ".zengy/plugins", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer root.close(io);
    var walker = try root.walk(a);
    defer walker.deinit();
    var receipts: std.ArrayList(Receipt) = .empty;
    while (try walker.next(io)) |entry| {
        if (!isReceipt(entry.path, entry.kind)) continue;
        const receipt_path = try std.fmt.allocPrint(a, ".zengy/plugins/{s}", .{entry.path});
        const content = try cwd.readFileAlloc(io, receipt_path, a, .limited(4096));
        try receipts.append(a, .{ .path = receipt_path, .content = content });
    }
    return receipts.items;
}

fn receiptPaths(a: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir) ![][]const u8 {
    var root = cwd.openDir(io, ".zengy/plugins", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer root.close(io);
    var walker = try root.walk(a);
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (!isReceipt(entry.path, entry.kind)) continue;
        try paths.append(a, try std.fmt.allocPrint(a, ".zengy/plugins/{s}", .{entry.path}));
    }
    return paths.items;
}

fn restorePluginReceipts(a: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, receipts: []const Receipt) !void {
    const current = try receiptPaths(a, io, cwd);
    for (current) |receipt_path| {
        var preserved = false;
        for (receipts) |receipt| if (std.mem.eql(u8, receipt_path, receipt.path)) {
            preserved = true;
        };
        if (!preserved) try deleteIfPresentAt(io, cwd, receipt_path);
    }
    for (receipts) |receipt| {
        if (!std.mem.startsWith(u8, receipt.path, ".zengy/plugins/") or !std.mem.eql(u8, std.fs.path.basename(receipt.path), "entry.txt")) return error.InvalidProjectTransaction;
        if (std.fs.path.dirname(receipt.path)) |dir| try cwd.createDirPath(io, dir);
        try writeAtomicAt(io, cwd, receipt.path, receipt.content);
    }
}

fn writeAtomicAt(io: std.Io, cwd: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    var file = try cwd.createFileAtomic(io, name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn deleteIfPresentAt(io: std.Io, cwd: std.Io.Dir, name: []const u8) !void {
    cwd.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Capture the managed metadata before invoking a mutating command. The caller
/// must hold the project operation lock. Source and binary caches are excluded.
pub fn begin(allocator: std.mem.Allocator, io: std.Io) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var snapshot: Snapshot = undefined;
    snapshot.version = 3;
    snapshot.author_manifest = null;
    snapshot.author_dependencies = null;
    inline for (files) |entry| {
        @field(snapshot, entry[0]) = try readOptional(a, io, entry[1]);
    }
    inline for (author_files) |entry| @field(snapshot, entry[0]) = try readOptional(a, io, entry[1]);
    snapshot.plugin_receipts = try capturePluginReceipts(a, io, std.Io.Dir.cwd());
    const bytes = try std.json.Stringify.valueAlloc(a, snapshot, .{});
    if (bytes.len > max_journal_size) return error.ProjectTransactionTooLarge;
    try writeAtomic(io, journal_path, bytes);
}

/// Roll back an interrupted or failed command. Keep the journal until all
/// restores succeed, so interruption during recovery can be retried safely.
pub fn recover(allocator: std.mem.Allocator, io: std.Io) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const journal = std.Io.Dir.cwd().openFile(io, journal_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer journal.close(io);
    if ((try journal.stat(io)).kind != .file) return error.InvalidProjectTransaction;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, journal_path, a, .limited(max_journal_size)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    const snapshot = try std.json.parseFromSliceLeaky(Snapshot, a, bytes, .{ .allocate = .alloc_always });
    if (snapshot.version < 1 or snapshot.version > 3) return error.InvalidProjectTransaction;
    inline for (files) |entry| {
        if (@field(snapshot, entry[0])) |content| {
            if (std.fs.path.dirname(entry[1])) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
            try writeAtomic(io, entry[1], content);
        } else try deleteIfPresent(io, entry[1]);
    }
    if (snapshot.version >= 2) {
        inline for (author_files) |entry| {
            if (@field(snapshot, entry[0])) |content| {
                if (std.fs.path.dirname(entry[1])) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
                try writeAtomic(io, entry[1], content);
            } else try deleteIfPresent(io, entry[1]);
        }
    }
    if (snapshot.version >= 3) try restorePluginReceipts(a, io, std.Io.Dir.cwd(), snapshot.plugin_receipts);
    try commit(io);
    std.debug.print("Rolled back the managed package transaction after a failed or interrupted command.\n", .{});
}

/// Remove the journal only after the operation has completed successfully.
pub fn commit(io: std.Io) !void {
    try std.Io.Dir.cwd().deleteFile(io, journal_path);
}

/// Only commands that mutate managed package metadata need a journal.
pub fn requiresTransaction(command: []const u8) bool {
    for ([_][]const u8{ "add", "install", "i", "remove", "update", "run" }) |candidate| {
        if (std.mem.eql(u8, command, candidate)) return true;
    }
    return false;
}

test "transaction commands exclude read-only and runtime operations" {
    try std.testing.expect(requiresTransaction("add"));
    try std.testing.expect(requiresTransaction("install"));
    try std.testing.expect(requiresTransaction("i"));
    try std.testing.expect(requiresTransaction("remove"));
    try std.testing.expect(requiresTransaction("update"));
    try std.testing.expect(requiresTransaction("run"));
    try std.testing.expect(!requiresTransaction("compose"));
    try std.testing.expect(!requiresTransaction("doctor"));
}

test "receipt recovery restores previous selections and removes new selections" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const cwd = tmp.dir;
    try cwd.createDirPath(io, ".zengy/plugins/provider/old-revision");
    try cwd.createDirPath(io, ".zengy/plugins/new-provider/new-revision");
    try cwd.writeFile(io, .{ .sub_path = ".zengy/plugins/provider/entry.txt", .data = "old-revision/libprovider.dll\n" });
    try cwd.writeFile(io, .{ .sub_path = ".zengy/plugins/provider/old-revision/entry.txt", .data = "old-revision/libprovider.dll\n" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const before = try capturePluginReceipts(a, io, cwd);

    try cwd.writeFile(io, .{ .sub_path = ".zengy/plugins/provider/entry.txt", .data = "new-revision/libprovider.dll\n" });
    try cwd.writeFile(io, .{ .sub_path = ".zengy/plugins/new-provider/entry.txt", .data = "new-revision/libnew.dll\n" });
    try cwd.writeFile(io, .{ .sub_path = ".zengy/plugins/new-provider/new-revision/entry.txt", .data = "new-revision/libnew.dll\n" });
    try restorePluginReceipts(a, io, cwd, before);

    const selected = try cwd.readFileAlloc(io, ".zengy/plugins/provider/entry.txt", a, .limited(4096));
    try std.testing.expectEqualStrings("old-revision/libprovider.dll\n", selected);
    try std.testing.expectError(error.FileNotFound, cwd.openFile(io, ".zengy/plugins/new-provider/entry.txt", .{}));
    try std.testing.expectError(error.FileNotFound, cwd.openFile(io, ".zengy/plugins/new-provider/new-revision/entry.txt", .{}));
}
