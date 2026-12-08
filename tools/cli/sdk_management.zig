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

fn gitOutput(allocator: std.mem.Allocator, io: std.Io, root: []const u8, argv: []const []const u8) ![]u8 {
    const result = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .path = root } });
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            allocator.free(result.stdout);
            return error.InvalidSdkCheckout;
        },
        else => {
            allocator.free(result.stdout);
            return error.InvalidSdkCheckout;
        },
    }
    const copy = try allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \t\r\n"));
    allocator.free(result.stdout);
    return copy;
}

fn sameStrings(left: []const []const u8, right: []const []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| if (!std.mem.eql(u8, a, b)) return false;
    return true;
}

/// A local package may update its engine declaration before `sdk use`, but
/// the migration only refreshes that metadata snapshot. Its graph, integration
/// contract, and external pins must still match the existing lock.
fn validateLocalMigrationManifest(a: std.mem.Allocator, entry: catalog.LockEntry, bytes: []const u8, target_version: []const u8) !void {
    const current = try @import("pkg_manifest.zig").parse(a, bytes);
    const previous = try @import("pkg_manifest.zig").parse(a, entry.integration_manifest);
    if (!std.mem.eql(u8, current.engine, target_version)) return error.SdkMigrationRequiresCompatiblePackages;
    if (!std.mem.eql(u8, current.name, entry.name) or !std.mem.eql(u8, current.version, entry.version)) return error.PackageIdentityChanged;
    if (current.integration == null or previous.integration == null or !std.meta.eql(current.integration.?, previous.integration.?)) return error.PackageIntegrationChanged;
    if (current.requires.len != previous.requires.len) return error.PackageDependencyGraphChanged;
    for (current.requires, previous.requires) |now, before| {
        if (!std.mem.eql(u8, now.name, before.name) or !std.mem.eql(u8, now.version, before.version) or !std.mem.eql(u8, now.source, before.source)) return error.PackageDependencyGraphChanged;
    }
    if (current.dependencies.len != entry.external_dependencies.len) return error.PackageExternalDependencyChanged;
    for (current.dependencies) |dependency| {
        var found = false;
        for (entry.external_dependencies) |pin| {
            if (std.mem.eql(u8, dependency.name, pin.name) and std.mem.eql(u8, dependency.url, pin.url) and sameStrings(dependency.platforms, pin.platforms)) found = true;
        }
        if (!found) return error.PackageExternalDependencyChanged;
    }
}

fn switchSource(init: std.process.Init, profile: []const u8, requested: []const u8) !void {
    const io = init.io;
    const a = init.gpa;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var lock = try catalog.readLock(alloc, io);
    const current = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", alloc, .limited(2 * 1024 * 1024));
    const official = std.mem.eql(u8, requested, catalog.engine_version) or std.mem.eql(u8, requested, "bundled");
    const source = if (official) try bundledSource() else requested;
    var local_sdk: ?[]const u8 = null;
    var target_version: []const u8 = catalog.engine_version;
    var sdk_revision: []const u8 = "";
    var sdk_relative: []const u8 = "";
    if (!official) {
        const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, source, alloc);
        local_sdk = absolute;
        const path = try std.fs.path.join(alloc, &.{ absolute, "build.zig.zon" });
        const candidate = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(2 * 1024 * 1024));
        target_version = try commands.rootVersion(alloc, candidate);
        _ = std.SemanticVersion.parse(target_version) catch return error.IncompatibleSdkVersion;
        const head = try gitOutput(alloc, io, absolute, &.{ "git", "rev-parse", "HEAD" });
        if (head.len != 40) return error.InvalidSdkCheckout;
        const status = try gitOutput(alloc, io, absolute, &.{ "git", "status", "--porcelain", "--untracked-files=all" });
        if (status.len != 0) return error.SdkCheckoutDirty;
        sdk_revision = head;
        const project_root = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", alloc);
        sdk_relative = try std.fs.path.relativeAlloc(alloc, project_root, null, project_root, absolute);
        if (std.fs.path.isAbsolute(sdk_relative)) return error.LocalSdkDifferentVolume;
        sdk_relative = try std.mem.replaceOwned(u8, alloc, sdk_relative, "\\", "/");
    }

    // Immutable packages must already be published with target-version
    // metadata. Editable packages may update only their engine declaration;
    // refresh that lock snapshot after validating their graph and pins.
    const entries = try alloc.dupe(catalog.LockEntry, lock.packages);
    for (entries) |*entry| {
        if (entry.integration_manifest.len == 0) return error.PackageIntegrationMetadataMissing;
        if (entry.local_path) |local_path| {
            const manifest_path = try std.fs.path.join(alloc, &.{ local_path, "zengy.toml" });
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, alloc, .limited(1024 * 1024));
            try validateLocalMigrationManifest(alloc, entry.*, bytes, target_version);
            entry.integration_manifest = bytes;
        } else {
            const metadata = try @import("pkg_manifest.zig").parse(alloc, entry.integration_manifest);
            if (!std.mem.eql(u8, metadata.engine, target_version)) {
                std.debug.print("Immutable package '{s}' is pinned for engine {s}, not target {s}; select a release built for the target SDK first.\n", .{ entry.name, metadata.engine, target_version });
                return error.SdkMigrationRequiresCompatiblePackages;
            }
        }
    }
    lock.packages = entries;
    var has_native = false;
    for (lock.packages) |entry| if (entry.kind == .native_plugin) {
        has_native = true;
    };
    if (has_native and local_sdk == null) return error.SdkNativeRebindRequiresLocalCheckout;

    lock.sdk_version = target_version;
    lock.sdk_revision = sdk_revision;
    lock.sdk_source_path = sdk_relative;
    if (local_sdk) |path| try @import("install.zig").rebindNativePackages(alloc, io, &lock, path, sdk_revision);

    const without_sdk = try commands.removeDependencyField(alloc, current, "zengy");
    try commands.writeZonAtomically(io, "build.zig.zon", without_sdk);
    if (official) {
        try process.runArgv(a, io, &.{ "zig", "fetch", "--save-exact=zengy", source });
    } else try commands.installEngineDependency(a, io, local_sdk.?, ".");
    const changed = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", alloc, .limited(2 * 1024 * 1024));
    _ = try commands.dependencyDeclaration(alloc, changed, "zengy");
    try catalog.writeLock(alloc, io, lock);
    try @import("composer.zig").writeGenerated(io, try @import("composer.zig").renderLockForProject(alloc, io, lock));
    // Compile against the selected source before committing metadata and receipts.
    try project.buildManaged(a, io, profile, "check", "-Doptimize=Debug", init.environ_map.get("ZENGY_WGPU_ROOT"), init.environ_map.get("ZENGY_SDL3_ROOT"));
    std.debug.print("SDK source selected and compile-checked: {s} (engine {s})\n", .{ source, target_version });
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
