//! Host-platform game distribution. Never copy the SDK, source tree or dependency caches.
const std = @import("std");
const builtin = @import("builtin");
const project = @import("project.zig");
const catalog = @import("catalog.zig");
const process = @import("process.zig");
const package_manifest = @import("pkg_manifest.zig");
const toml = @import("toml_format").TomlService;

const engine_license = @embedFile("embedded_licenses/LICENSE-Zengy.txt");
const sdl3_license = @embedFile("embedded_licenses/LICENSE-SDL3.txt");
const wgpu_mit_license = @embedFile("embedded_licenses/LICENSE-wgpu-native-MIT.txt");
const wgpu_apache_license = @embedFile("embedded_licenses/LICENSE-wgpu-native-APACHE.txt");

fn safePath(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or std.fs.path.isAbsolute(path)) return false;
    for (path) |c| if (c < 32 or c == 127 or c == '\\' or c == ':' or c == '"') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.') return false;
        if (std.mem.endsWith(u8, part, ".") or std.mem.endsWith(u8, part, " ")) return false;
    }
    return true;
}

fn safeOutput(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    // Fixed source/build locations must never become an export destination.
    for ([_][]const u8{ "src", "assets", "scripts", "ui", "zig-out", "build", "include", "licenses" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) return false;
    }
    return true;
}

test "export paths reject traversal and reserved project content" {
    try std.testing.expect(safeOutput("release-build"));
    try std.testing.expect(!safeOutput("../outside"));
    try std.testing.expect(!safeOutput("assets"));
    try std.testing.expect(!safeOutput(".hidden"));
    try std.testing.expect(safePath("assets/sprites/player.png"));
    try std.testing.expect(!safePath("../outside.txt"));
    try std.testing.expect(!safePath("assets/.secret"));
    try std.testing.expect(!safePath("assets/drive:name"));
}

/// Verify each component independently before copying. Do not follow links
/// from the selected project or generated artifact directories.
fn verifyFile(io: std.Io, dir: std.Io.Dir, path: []const u8) anyerror!void {
    if (std.mem.indexOfScalar(u8, path, '/')) |at| {
        const parent = try dir.openDir(io, path[0..at], .{ .follow_symlinks = false });
        defer parent.close(io);
        return verifyFile(io, parent, path[at + 1 ..]);
    }
    const handle = try dir.openFile(io, path, .{ .follow_symlinks = false });
    defer handle.close(io);
    const stat = try handle.stat(io);
    if (stat.kind != .file) return error.ExportUnsupportedFile;
}

fn copyFile(io: std.Io, source: std.Io.Dir, from: []const u8, dest: std.Io.Dir, to: []const u8) !void {
    try verifyFile(io, source, from);
    if (std.fs.path.dirname(to)) |parent| try dest.createDirPath(io, parent);
    try source.copyFile(from, dest, to, io, .{});
}

fn copyContent(a: std.mem.Allocator, io: std.Io, dest: std.Io.Dir, root: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const source = cwd.openDir(io, root, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer source.close(io);
    try dest.createDirPath(io, root);
    const target = try dest.openDir(io, root, .{});
    defer target.close(io);
    var walker = try source.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        // Hidden files, links and special devices are not distribution assets.
        if (!safePath(entry.basename)) return error.ExportUnsupportedContent;
        switch (entry.kind) {
            .directory => try target.createDirPath(io, entry.path),
            .file => {
                const handle = try entry.dir.openFile(io, entry.basename, .{ .follow_symlinks = false });
                handle.close(io);
                try entry.dir.copyFile(entry.basename, target, entry.path, io, .{});
            },
            else => return error.ExportUnsupportedContent,
        }
    }
}

fn copyNative(a: std.mem.Allocator, io: std.Io, dest: std.Io.Dir, entry: catalog.LockEntry) !void {
    const revision = if (entry.artifact_revision.len != 0)
        try catalog.hostArtifactRevision(a, entry.artifact_revision, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch))
    else if (entry.local_path != null) "local" else entry.commit;
    const cwd = std.Io.Dir.cwd();
    const root = try std.fmt.allocPrint(a, ".zengy/plugins/{s}/{s}", .{ entry.name, revision });
    const receipt = try std.fmt.allocPrint(a, "{s}/entry.txt", .{root});
    try verifyFile(io, cwd, receipt);
    const bytes = try cwd.readFileAlloc(io, receipt, a, .limited(1024));
    const value = std.mem.trim(u8, bytes, " \r\n\t");
    const at = std.mem.indexOfScalar(u8, value, '/') orelse return error.InvalidPluginEntry;
    if (!std.mem.eql(u8, revision, value[0..at])) return error.InvalidPluginEntry;
    const library = value[at + 1 ..];
    if (!safePath(library) or std.mem.indexOfScalar(u8, library, '/') != null or !@import("install.zig").isPluginLib(library)) return error.InvalidPluginEntry;
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, library });
    try copyFile(io, cwd, receipt, dest, receipt);
    try copyFile(io, cwd, path, dest, path);
}

fn writeBytes(io: std.Io, dest: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try dest.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

fn copyDesktopLibraries(a: std.mem.Allocator, io: std.Io, dest: std.Io.Dir) !void {
    const names = switch (builtin.os.tag) {
        .windows => [_][]const u8{ "SDL3.dll", "wgpu_native.dll" },
        .linux => [_][]const u8{ "libSDL3.so.0", "libwgpu_native.so" },
        .macos => [_][]const u8{ "libSDL3.0.dylib", "libwgpu_native.dylib" },
        else => return error.UnsupportedDesktopPlatform,
    };
    for (names) |name| {
        try copyFile(io, std.Io.Dir.cwd(), try std.fmt.allocPrint(a, "zig-out/bin/{s}", .{name}), dest, name);
    }
}

fn copyExternalRuntimeArtifacts(a: std.mem.Allocator, io: std.Io, dest: std.Io.Dir, lock: catalog.Lock) !void {
    for (lock.packages) |entry| {
        if (entry.integration_manifest.len == 0) continue;
        const manifest = try package_manifest.parse(a, entry.integration_manifest);
        for (manifest.installs) |install| {
            if (!package_manifest.platformMatches(install.platforms, package_manifest.host_platform)) continue;
            const basename = std.fs.path.basename(install.path);
            if (!safePath(basename)) return error.InvalidExternalRuntimePath;
            const source = try std.fmt.allocPrint(a, "zig-out/bin/{s}", .{basename});
            try copyFile(io, std.Io.Dir.cwd(), source, dest, basename);
        }
    }
}

fn inspectMacDependency(a: std.mem.Allocator, io: std.Io, binary: []const u8, needle: []const u8, replacement: []const u8) !void {
    const result = try std.process.run(a, io, .{ .argv = &.{ "otool", "-L", binary } });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.ExportDependencyInspectionFailed,
        else => return error.ExportDependencyInspectionFailed,
    }
    var found = false;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        const end = std.mem.indexOf(u8, line, " (compatibility version") orelse continue;
        const dependency = std.mem.trim(u8, line[0..end], " \t\r\n");
        if (std.mem.indexOf(u8, dependency, needle) == null) continue;
        try process.runArgv(a, io, &.{ "install_name_tool", "-change", dependency, replacement, binary });
        found = true;
    }
    if (!found) return error.ExportRuntimeDependencyMissing;
}

fn relocateMacRuntime(a: std.mem.Allocator, io: std.Io, output: []const u8) !void {
    const runtime = try std.fmt.allocPrint(a, "{s}/zengy-runtime", .{output});
    const sdl = try std.fmt.allocPrint(a, "{s}/libSDL3.0.dylib", .{output});
    const wgpu = try std.fmt.allocPrint(a, "{s}/libwgpu_native.dylib", .{output});
    try inspectMacDependency(a, io, runtime, "libSDL3", "@executable_path/libSDL3.0.dylib");
    try inspectMacDependency(a, io, runtime, "libwgpu_native", "@executable_path/libwgpu_native.dylib");
    try process.runArgv(a, io, &.{ "install_name_tool", "-id", "@rpath/libSDL3.0.dylib", sdl });
    try process.runArgv(a, io, &.{ "install_name_tool", "-id", "@rpath/libwgpu_native.dylib", wgpu });
    try process.runArgv(a, io, &.{ "codesign", "--force", "--sign", "-", sdl });
    try process.runArgv(a, io, &.{ "codesign", "--force", "--sign", "-", wgpu });
    try process.runArgv(a, io, &.{ "codesign", "--force", "--sign", "-", runtime });
}

fn writeLicenses(io: std.Io, dest: std.Io.Dir, desktop: bool) !void {
    try writeBytes(io, dest, "LICENSE-Zengy.txt", engine_license);
    if (desktop) {
        try writeBytes(io, dest, "LICENSE-SDL3.txt", sdl3_license);
        try writeBytes(io, dest, "LICENSE-wgpu-native-MIT.txt", wgpu_mit_license);
        try writeBytes(io, dest, "LICENSE-wgpu-native-APACHE.txt", wgpu_apache_license);
    }
}

fn validatePackageLicenseRequirements(a: std.mem.Allocator, lock: catalog.Lock) !void {
    for (lock.packages) |entry| {
        if (entry.integration_manifest.len == 0) continue;
        const manifest = try package_manifest.parse(a, entry.integration_manifest);
        var installs_runtime_artifacts = false;
        for (manifest.installs) |install| {
            if (package_manifest.platformMatches(install.platforms, package_manifest.host_platform)) installs_runtime_artifacts = true;
        }
        if (installs_runtime_artifacts and manifest.license_files.len == 0) return error.PackageLicenseFilesRequired;
    }
}

fn copyPackageLicenses(a: std.mem.Allocator, io: std.Io, dest: std.Io.Dir, lock: catalog.Lock) !void {
    const cwd = std.Io.Dir.cwd();
    for (lock.packages) |entry| {
        if (entry.integration_manifest.len == 0) continue;
        const manifest = try package_manifest.parse(a, entry.integration_manifest);
        if (manifest.license_files.len == 0) continue;
        if (!safePath(entry.name)) return error.InvalidPackageLicenseName;
        const source_path = try @import("install.zig").materializeLockedPackageSource(a, io, entry);
        const source = try cwd.openDir(io, source_path, .{ .follow_symlinks = false });
        defer source.close(io);
        for (manifest.license_files) |license_path| {
            if (!safePath(license_path)) return error.InvalidPackageLicensePath;
            const output_path = try std.fmt.allocPrint(a, "licenses/packages/{s}/{s}", .{ entry.name, license_path });
            copyFile(io, source, license_path, dest, output_path) catch |err| switch (err) {
                error.FileNotFound => return error.PackageLicenseFileMissing,
                else => return err,
            };
        }
    }
}

test "package export requires licenses for host runtime artifacts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const artifact = try std.fmt.allocPrint(
        a,
        "name = \"external-runtime\"\nlicense_files = [\"LICENSE\"]\n[[dependency]]\nname = \"runtime\"\nurl = \"https://example.invalid/runtime.zip\"\nplatforms = [\"{s}\"]\n[[install]]\ndependency = \"runtime\"\npath = \"bin/runtime.dll\"\nplatforms = [\"{s}\"]\n",
        .{ package_manifest.host_platform, package_manifest.host_platform },
    );
    defer a.free(artifact);
    const missing = try std.fmt.allocPrint(
        a,
        "name = \"external-runtime\"\n[[dependency]]\nname = \"runtime\"\nurl = \"https://example.invalid/runtime.zip\"\nplatforms = [\"{s}\"]\n[[install]]\ndependency = \"runtime\"\npath = \"bin/runtime.dll\"\nplatforms = [\"{s}\"]\n",
        .{ package_manifest.host_platform, package_manifest.host_platform },
    );
    defer a.free(missing);
    const valid_lock = catalog.Lock{ .packages = &.{.{ .name = "external-runtime", .version = "1.0.0", .module = "external_runtime", .kind = .zig_module, .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .zig_hash = "runtime-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .integration_manifest = artifact }} };
    try validatePackageLicenseRequirements(a, valid_lock);
    const invalid_lock = catalog.Lock{ .packages = &.{.{ .name = "external-runtime", .version = "1.0.0", .module = "external_runtime", .kind = .zig_module, .commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .zig_hash = "runtime-1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .integration_manifest = missing }} };
    try std.testing.expectError(error.PackageLicenseFilesRequired, validatePackageLicenseRequirements(a, invalid_lock));
}

pub fn dispatch(init: std.process.Init, args: anytype) !void {
    const a = init.gpa;
    const io = init.io;
    const profile = (try project.managedProfile(a, io)) orelse return error.ManagedProjectRequired;
    var output: []const u8 = "dist";
    if (args.next()) |flag| {
        if (!std.mem.eql(u8, flag, "--output")) return error.InvalidExportArguments;
        output = args.next() orelse return error.MissingExportOutput;
        if (args.next() != null) return error.InvalidExportArguments;
    }
    if (!safeOutput(output)) return error.InvalidExportOutput;
    const cwd = std.Io.Dir.cwd();
    if (process.cwdFileExists(io, output)) return error.ExportDestinationExists;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bytes = try cwd.readFileAlloc(io, "game.toml", alloc, .limited(4 * 1024 * 1024));
    const manifest = try toml.parseGameManifest(alloc, bytes);
    // Initial export handles managed composition only. Explicit unmanaged
    // plugins may carry external dependencies or absolute paths.
    if (manifest.plugins.len != 0) return error.ExportExplicitPluginsUnsupported;
    for ([_][]const u8{ manifest.entry_script, manifest.ui }) |path| {
        if (path.len == 0) continue;
        if (!safePath(path)) return error.InvalidExportContentPath;
        try verifyFile(io, cwd, path);
    }
    if (std.mem.eql(u8, profile, "headless") and !std.mem.eql(u8, manifest.mode, "headless")) return error.ExportProfileMismatch;
    const desktop = std.mem.eql(u8, profile, "desktop");
    const lock = try catalog.readLock(alloc, io);
    try validatePackageLicenseRequirements(alloc, lock);
    try project.buildManaged(a, io, profile, "runtime", "-Doptimize=ReleaseSafe", init.environ_map.get("ZENGY_WGPU_ROOT"), init.environ_map.get("ZENGY_SDL3_ROOT"));
    try cwd.createDir(io, output, .default_dir);
    errdefer cwd.deleteTree(io, output) catch {};
    const dest = try cwd.openDir(io, output, .{ .follow_symlinks = false });
    defer dest.close(io);
    const binary = if (builtin.os.tag == .windows) "zengy-runtime.exe" else "zengy-runtime";
    const binary_path = try std.fmt.allocPrint(alloc, "zig-out/bin/{s}", .{binary});
    try copyFile(io, cwd, binary_path, dest, binary);
    if (desktop) try copyDesktopLibraries(alloc, io, dest);
    try copyFile(io, cwd, "game.toml", dest, "game.toml");
    for ([_][]const u8{ "assets", "scripts", "ui", "licenses" }) |root| try copyContent(alloc, io, dest, root);
    for ([_][]const u8{ manifest.entry_script, manifest.ui }) |path| {
        if (path.len != 0) try copyFile(io, cwd, path, dest, path);
    }
    for (lock.packages) |entry| {
        if (entry.kind == .native_plugin) try copyNative(alloc, io, dest, entry);
    }
    try copyPackageLicenses(alloc, io, dest, lock);
    try copyExternalRuntimeArtifacts(alloc, io, dest, lock);
    try writeLicenses(io, dest, desktop);
    if (builtin.os.tag == .macos and desktop) try relocateMacRuntime(alloc, io, output);
    const readme = try dest.createFile(io, "RUN.txt", .{ .exclusive = true });
    defer readme.close(io);
    const run_instructions = if (desktop) (if (builtin.os.tag == .windows)
        "Launch zengy-runtime.exe. Zig and the Zengy CLI are not required.\n"
    else
        "Launch ./zengy-runtime. Zig and the Zengy CLI are not required.\n") else if (builtin.os.tag == .windows)
        "Open a terminal in this folder and run zengy-runtime.exe --ticks 60. Zig and the Zengy CLI are not required.\n"
    else
        "Open a terminal in this folder and run ./zengy-runtime --ticks 60. Zig and the Zengy CLI are not required.\n";
    try readme.writeStreamingAll(io, run_instructions);
    std.debug.print("Exported host-platform {s} game to {s}/. Run from that directory.\n", .{ if (desktop) "desktop" else "headless", output });
}
