//! File Watcher Adapter Tests (`src/platform/filesystem/tests/file_watcher_tests.zig`).
//!
//! Validates `official.tooling.file_watcher` (`lookout` adapter) registration
//! and path containment helpers under Zig 0.17.1.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const file_watcher = @import("file_watcher");

test "FileWatcherService registers and resolves watch paths via lookout" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(file_watcher.module());
    try app.initialize();

    try testing.expect(app.services.hasService("engine.tooling.file_watcher", 1));
    try testing.expect(file_watcher.FileWatcherService.isWithin("/project/assets", "/project/assets/player.png"));
    try testing.expectEqualStrings("player.png", file_watcher.FileWatcherService.relativeTo("/project/assets", "/project/assets/player.png").?);
    try testing.expect(!file_watcher.FileWatcherService.isWithin("/project/assets", "/project/other/x.png"));
}

test "DirectoryWatcher detects file size and mtime changes via pollModifiedFiles" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "watched.txt", .data = "v1" });
    const full_path = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &tmp.sub_path, "watched.txt" });
    defer testing.allocator.free(full_path);

    var watcher = file_watcher.DirectoryWatcher.init(testing.allocator, testing.io);
    defer watcher.deinit();

    try watcher.watchFile(full_path);
    try testing.expectEqual(@as(usize, 1), watcher.watchedCount());

    var modified: std.ArrayList([]const u8) = .empty;
    defer modified.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 0), try file_watcher.FileWatcherService.pollModifiedFiles(&watcher, &modified));
    try testing.expectEqual(@as(usize, 0), modified.items.len);

    // Modify file size so change is detected even on coarse-grained filesystem clocks
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "watched.txt", .data = "v2-updated" });

    try testing.expectEqual(@as(usize, 1), try watcher.pollModifiedFiles(&modified));
    try testing.expectEqual(@as(usize, 1), modified.items.len);
    try testing.expectEqualStrings(full_path, modified.items[0]);

    try testing.expect(watcher.unwatchFile(full_path));
    try testing.expectEqual(@as(usize, 0), watcher.watchedCount());
}
