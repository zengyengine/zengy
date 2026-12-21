//! Automatic scene reload (A06.5): `SceneWatcher` connects the asset service's hot reload to `SceneInstance.reload`.
//!
//! Each watched instance names the `.zsn` scene asset it was loaded from (`project://scenes/enemy.zsn#Enemy`). On
//! `poll`, the watcher first lets the asset service check its sources for changed files (`AssetService.pollHotReload`),
//! then moves every watched instance whose scene changed to the new definition with `SceneInstance.reload`. The reload
//! keeps local overrides and reports conflicts exactly as a manual reload does.
//!
//! Included documents (ZSN v2 `include`, also with arguments) are dependencies of the including document. When an
//! included file changes, the service reloads it and marks the including document as invalidated without parsing it
//! again. The watcher sees that the including document changed while its scene did not, reloads the including document
//! so its scene is parsed with the new include, and then reloads the instance.
//!
//! ```zig
//! var watcher = composition.SceneWatcher.init(allocator);
//! defer watcher.deinit();
//! try watcher.watch(&service, &instance, "project://scenes/enemy.zsn#Enemy", .{});
//! // Once per frame, on the thread that owns the asset service and the World, outside any query:
//! _ = try watcher.poll(&service, ctx, .{});
//! ```
//!
//! Failure handling: a file that no longer parses keeps the previous scene asset live (the service records the error,
//! see `AssetService.getReloadError`), so the instance is not touched. A reload that the instance rejects (for example
//! `UnsupportedStructuralChange`) leaves the instance unchanged, is counted in `PollResult.failed`, and is kept as
//! `lastError` until the next change of the same scene succeeds. The watcher does not retry the same change every frame.
//!
//! A scene whose new definition has the same fingerprint as the instance's authored baseline is not reloaded, so a
//! change to an unrelated dependency (a mesh named with `@asset`) does not bump the instance revision. Asset templates
//! (`AssetTemplate`) need no reinstantiation: their leases follow the reloaded asset in place.
//!
//! Ownership: the watcher borrows every instance and the asset service. Unwatch an instance (or deinit the watcher)
//! before the instance is released. A despawned instance is skipped.

const std = @import("std");
const assets = @import("assets");
const definition = @import("definition.zig");
const instance_mod = @import("instance.zig");
const reload_mod = @import("reload.zig");

const Definition = definition.Definition;
const SceneInstance = instance_mod.SceneInstance;
const LoadContext = instance_mod.LoadContext;

/// How `SceneWatcher.poll` checks asset sources for changed files before it looks at the watched scenes.
pub const SourcePolling = enum {
    /// Call `AssetService.pollHotReload`, which checks every source-backed asset.
    poll_all,
    /// Do not check sources. Use it when the caller already polls the service (for example with a budget).
    skip,
};

/// Options of `SceneWatcher.poll`.
pub const PollOptions = struct {
    sources: SourcePolling = .poll_all,
    /// Receives the conflicts of every reload in this poll when not null.
    report: ?*reload_mod.Report = null,
};

/// What one `SceneWatcher.poll` did.
pub const PollResult = struct {
    /// Files the asset service reloaded during this poll (0 with `.skip`).
    sources_reloaded: usize = 0,
    /// Instances moved to a new definition.
    instances_reloaded: usize = 0,
    /// Instances whose reload failed; each keeps its previous state, and `lastError` names the error.
    failed: usize = 0,
};

/// Errors of `SceneWatcher.watch`.
pub const WatchError = error{
    /// The URI has no `#label`, so it names a document rather than one of its scenes.
    SceneLabelRequired,
    /// The scene asset is not loaded in the service. Load it (`AssetService.load(Definition, uri)`) first.
    SceneAssetNotLoaded,
    /// The instance is already watched.
    AlreadyWatched,
    OutOfMemory,
};

/// Reloads watched scene instances when their `.zsn` source or an included document changes. See the module doc.
pub const SceneWatcher = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        instance: *SceneInstance,
        /// Scene asset URI with its label. Owned.
        scene_uri: []u8,
        /// Document URI without the label. Owned.
        source_uri: []u8,
        options: reload_mod.Options,
        scene_version: u32,
        source_version: u32,
        last_error: ?anyerror = null,
    };

    /// Returns a watcher with no instances.
    pub fn init(allocator: std.mem.Allocator) SceneWatcher {
        return .{ .allocator = allocator };
    }

    /// Stops watching every instance and releases the watcher's memory. The instances are not changed.
    pub fn deinit(self: *SceneWatcher) void {
        for (self.entries.items) |entry| self.freeEntry(entry);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Starts reloading `instance` when the scene asset `scene_uri` changes. `scene_uri` names one scene of a loaded
    /// `.zsn` document, with its label. The current asset versions become the baseline, so only later changes reload.
    /// `options` is passed to every `SceneInstance.reload`.
    pub fn watch(
        self: *SceneWatcher,
        service: *const assets.AssetService,
        instance: *SceneInstance,
        scene_uri: []const u8,
        options: reload_mod.Options,
    ) WatchError!void {
        if (self.indexOf(instance) != null) return error.AlreadyWatched;
        const hash_at = std.mem.indexOfScalar(u8, scene_uri, '#') orelse return error.SceneLabelRequired;
        const source_uri = scene_uri[0..hash_at];
        const scene_version = versionOf(service, scene_uri) orelse return error.SceneAssetNotLoaded;
        const source_version = versionOf(service, source_uri) orelse return error.SceneAssetNotLoaded;

        const scene_copy = try self.allocator.dupe(u8, scene_uri);
        errdefer self.allocator.free(scene_copy);
        const source_copy = try self.allocator.dupe(u8, source_uri);
        errdefer self.allocator.free(source_copy);
        try self.entries.append(self.allocator, .{
            .instance = instance,
            .scene_uri = scene_copy,
            .source_uri = source_copy,
            .options = options,
            .scene_version = scene_version,
            .source_version = source_version,
        });
    }

    /// Stops watching `instance`. Returns false when it was not watched.
    pub fn unwatch(self: *SceneWatcher, instance: *const SceneInstance) bool {
        const index = self.indexOf(instance) orelse return false;
        self.freeEntry(self.entries.orderedRemove(index));
        return true;
    }

    /// Returns whether `instance` is watched.
    pub fn isWatched(self: *const SceneWatcher, instance: *const SceneInstance) bool {
        return self.indexOf(instance) != null;
    }

    /// Error of the last reload of `instance` that failed, or null when the last reload succeeded, none ran yet, or
    /// the instance is not watched.
    pub fn lastError(self: *const SceneWatcher, instance: *const SceneInstance) ?anyerror {
        const index = self.indexOf(instance) orelse return null;
        return self.entries.items[index].last_error;
    }

    /// Checks sources (per `options.sources`) and reloads every watched instance whose scene changed. Call it on the
    /// thread that owns the asset service and the World, at a frame boundary and outside any open query: a reload
    /// spawns, despawns and writes components. Instances are visited in the order they were watched.
    ///
    /// Errors: those of `AssetService.pollHotReload` and `OutOfMemory`. A failed instance reload is not an error of
    /// the poll; see `PollResult.failed` and `lastError`.
    pub fn poll(self: *SceneWatcher, service: *assets.AssetService, ctx: LoadContext, options: PollOptions) !PollResult {
        var result: PollResult = .{};
        if (options.sources == .poll_all) result.sources_reloaded = try service.pollHotReload();

        for (self.entries.items) |*entry| {
            if (entry.instance.despawned) continue;
            const source_version = versionOf(service, entry.source_uri) orelse continue;
            var scene_version = versionOf(service, entry.scene_uri) orelse continue;

            if (source_version != entry.source_version and scene_version == entry.scene_version) {
                // The document was invalidated by a changed dependency, such as an included document, without being
                // parsed again. Parse it again so its scene reflects the dependency. A parse failure keeps the old
                // scene live and is recorded by the service.
                service.reloadUri(entry.source_uri) catch {};
                scene_version = versionOf(service, entry.scene_uri) orelse continue;
            }
            entry.source_version = versionOf(service, entry.source_uri) orelse entry.source_version;
            if (scene_version == entry.scene_version) continue;
            entry.scene_version = scene_version;

            const handle = (service.findByUri(entry.scene_uri) catch null) orelse continue;
            const next = service.getTyped(Definition, handle) orelse continue;
            if (try sameDefinition(self.allocator, next, &entry.instance.authored)) {
                entry.last_error = null;
                continue;
            }
            if (entry.instance.reload(ctx, next, entry.options, options.report)) |_| {
                entry.last_error = null;
                result.instances_reloaded += 1;
            } else |err| {
                if (err == error.OutOfMemory) return err;
                entry.last_error = err;
                result.failed += 1;
            }
        }
        return result;
    }

    fn indexOf(self: *const SceneWatcher, instance: *const SceneInstance) ?usize {
        for (self.entries.items, 0..) |entry, i| {
            if (entry.instance == instance) return i;
        }
        return null;
    }

    fn freeEntry(self: *SceneWatcher, entry: Entry) void {
        self.allocator.free(entry.scene_uri);
        self.allocator.free(entry.source_uri);
    }
};

fn versionOf(service: *const assets.AssetService, uri: []const u8) ?u32 {
    const handle = (service.findByUri(uri) catch return null) orelse return null;
    return service.getVersion(handle);
}

fn sameDefinition(allocator: std.mem.Allocator, a: *const Definition, b: *const Definition) !bool {
    const fa = a.fingerprint(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const fb = b.fingerprint(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return std.mem.eql(u8, &fa, &fb);
}
