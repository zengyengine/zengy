//! Optional File Watcher Adapter Package (`official.tooling.file_watcher`).
//!
//! Wraps the external `lookout` filesystem watcher behind a stable engine
//! capability (`engine.tooling.file_watcher/1`) for hot reload of scripts,
//! UI markup, and assets without adding OS watcher code to `src/core/`.

const std = @import("std");
const engine = @import("engine");
const lookout = @import("lookout");

pub const MODULE_OWNER_ID: u64 = 2012;

/// Recorded file metadata snapshot used by `DirectoryWatcher`.
pub const WatchedFileState = struct {
    mtime_ns: i128,
    size: u64,
};

/// Portable polling-based file/directory watcher recording modification timestamps
/// and byte sizes so `AssetService.pollHotReload()` works seamlessly on filesystem assets.
pub const DirectoryWatcher = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    files: std.StringHashMapUnmanaged(WatchedFileState) = .empty,

    /// Initializes a `DirectoryWatcher` backed by `io`.
    pub fn init(allocator: std.mem.Allocator, io: std.Io) DirectoryWatcher {
        return .{
            .allocator = allocator,
            .io = io,
        };
    }

    /// Releases all watched path keys and internal map storage.
    pub fn deinit(self: *DirectoryWatcher) void {
        var it = self.files.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.files.deinit(self.allocator);
        self.* = undefined;
    }

    /// Registers `path` for change polling, recording its current `mtime_ns` and `size`
    /// if the file is currently accessible.
    pub fn watchFile(self: *DirectoryWatcher, path: []const u8) !void {
        const state: WatchedFileState = if (std.Io.Dir.cwd().statFile(self.io, path, .{})) |st|
            .{ .mtime_ns = st.mtime.nanoseconds, .size = st.size }
        else |_|
            .{ .mtime_ns = 0, .size = 0 };

        if (self.files.getPtr(path)) |existing| {
            existing.* = state;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(key_copy);
        try self.files.put(self.allocator, key_copy, state);
    }

    /// Stops watching `path`. Returns `true` if `path` was being watched.
    pub fn unwatchFile(self: *DirectoryWatcher, path: []const u8) bool {
        if (self.files.fetchRemove(path)) |kv| {
            self.allocator.free(kv.key);
            return true;
        }
        return false;
    }

    /// Returns the number of currently watched file paths.
    pub fn watchedCount(self: *const DirectoryWatcher) usize {
        return self.files.count();
    }

    /// Polls all watched files and appends any paths whose `mtime_ns` or `size` changed
    /// since the last poll into `out_modified`. Returned slices remain valid while watched.
    pub fn pollModifiedFiles(self: *DirectoryWatcher, out_modified: *std.ArrayList([]const u8)) !usize {
        var changed: usize = 0;
        var it = self.files.iterator();
        while (it.next()) |entry| {
            const st = std.Io.Dir.cwd().statFile(self.io, entry.key_ptr.*, .{}) catch continue;
            const cur_mtime: i128 = st.mtime.nanoseconds;
            const cur_size: u64 = st.size;
            if (cur_mtime != entry.value_ptr.mtime_ns or cur_size != entry.value_ptr.size) {
                entry.value_ptr.mtime_ns = cur_mtime;
                entry.value_ptr.size = cur_size;
                try out_modified.append(self.allocator, entry.key_ptr.*);
                changed += 1;
            }
        }
        return changed;
    }
};

/// Engine adapter service over `lookout`.
pub const FileWatcherService = struct {
    /// Checks whether `candidate` is equal to or inside `base` directory using `lookout.path`.
    pub fn isWithin(base: []const u8, candidate: []const u8) bool {
        return lookout.path.within(base, candidate);
    }

    /// Returns the relative sub-path of `candidate` under `base`, or `null` if outside.
    pub fn relativeTo(base: []const u8, candidate: []const u8) ?[]const u8 {
        return lookout.path.relative(base, candidate);
    }

    /// Convenience helper delegating to `DirectoryWatcher.pollModifiedFiles`.
    pub fn pollModifiedFiles(watcher: *DirectoryWatcher, out_modified: *std.ArrayList([]const u8)) !usize {
        return watcher.pollModifiedFiles(out_modified);
    }
};

var g_watcher_service = FileWatcherService{};

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    try app.services.register(.{
        .capability = "engine.tooling.file_watcher",
        .major_version = 1,
        .provider_id = "official.tooling.file_watcher.lookout",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = &g_watcher_service,
        .api_size = @sizeOf(FileWatcherService),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
}

pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.tooling.file_watcher",
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.tooling.file_watcher/1"},
        },
        .build = buildModule,
        .stop = stopModule,
    };
}
