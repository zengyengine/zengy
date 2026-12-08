//! Author manifest requirements without inventing a second package resolver.
const std = @import("std");
const pkg = @import("pkg_manifest.zig");
const project = @import("project.zig");
const catalog = @import("catalog.zig");
const commands = @import("plugin_commands.zig");
const operation = @import("project_operation.zig");

pub fn readManifest(a: std.mem.Allocator, io: std.Io) !pkg.Manifest {
    if ((try project.managedProfile(a, io)) != null) return error.PackageProjectRequired;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "zengy.toml", a, .limited(1024 * 1024));
    const manifest = try pkg.parse(a, bytes);
    if (manifest.name.len == 0 or manifest.integration == null) return error.MissingIntegrationMetadata;
    _ = try std.SemanticVersion.parse(manifest.version);
    if (!std.mem.eql(u8, manifest.engine, catalog.engine_version)) return error.IncompatibleCommunitySdk;
    const zon = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", a, .limited(2 * 1024 * 1024));
    try commands.validateZon(a, zon);
    _ = try commands.dependencyDeclaration(a, zon, "zengy");
    try std.Io.Dir.cwd().access(io, "build.zig", .{});
    return manifest;
}

pub fn validate(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const metadata = try readManifest(arena.allocator(), init.io);
    std.debug.print("Valid package manifest: {s}@{s}; {d} declared requirements. Run zengy test and a clean consumer smoke before publishing.\n", .{ metadata.name, metadata.version, metadata.requires.len });
}

pub fn declare(init: std.process.Init, source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;
    _ = try readManifest(a, io);
    try operation.acquire(io);
    defer operation.release(io);
    try operation.recover(a, io);
    const metadata = try readManifest(a, io);
    if (std.mem.eql(u8, source, ".") or std.mem.eql(u8, source, "./")) return error.CannotInstallProjectIntoItself;
    const requirement = try @import("install.zig").resolveAuthorRequirement(a, io, source, metadata.name);
    for (metadata.requires) |existing| {
        if (!std.mem.eql(u8, existing.name, requirement.name)) continue;
        if (std.mem.eql(u8, existing.version, requirement.version) and std.mem.eql(u8, existing.source, requirement.source)) return;
        return error.RequirementAlreadyDeclared;
    }
    // No escaping or arbitrary TOML expressions in generated requirements.
    for (requirement.source) |c| if (c < 32 or c == 127 or c == '"' or c == '\\') return error.InvalidRequirementSource;
    const original = try std.Io.Dir.cwd().readFileAlloc(io, "zengy.toml", a, .limited(1024 * 1024));
    const source_field = if (requirement.source.len == 0) "" else try std.fmt.allocPrint(a, "source = \"{s}\"\n", .{requirement.source});
    const updated = try std.fmt.allocPrint(a, "{s}\n[[requires]]\nname = \"{s}\"\nversion = \"{s}\"\n{s}", .{ original, requirement.name, requirement.version, source_field });
    _ = try pkg.parse(a, updated);
    // Single-file atomic commit. The consumer resolver will compose this graph.
    try commands.writeZonAtomically(io, "zengy.toml", updated);
    std.debug.print("Declared {s}@{s}. Consumer dependency resolution is enabled; standalone build imports still need author wiring.\n", .{ requirement.name, requirement.version });
}
