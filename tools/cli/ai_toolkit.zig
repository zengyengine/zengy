//! Offline opt-in consumer guidance. Existing user files are never replaced.
const std = @import("std");
const project = @import("project.zig");
const process = @import("process.zig");

const Skill = struct { name: []const u8, bytes: []const u8 };
const skills = [_]Skill{
    .{ .name = "zengy-sdk", .bytes = @embedFile("ai_templates/zengy-sdk.md") },
    .{ .name = "zengy-cli", .bytes = @embedFile("ai_templates/zengy-cli.md") },
    .{ .name = "zengy-packages", .bytes = @embedFile("ai_templates/zengy-packages.md") },
    .{ .name = "zengy-ecs", .bytes = @embedFile("ai_templates/zengy-ecs.md") },
    .{ .name = "zengy-physics-core", .bytes = @embedFile("ai_templates/zengy-physics-core.md") },
    .{ .name = "zengy-ui-core", .bytes = @embedFile("ai_templates/zengy-ui-core.md") },
    .{ .name = "zengy-rendering", .bytes = @embedFile("ai_templates/zengy-rendering.md") },
    .{ .name = "zengy-shaders-materials", .bytes = @embedFile("ai_templates/zengy-shaders-materials.md") },
    .{ .name = "zengy-assets-scenes", .bytes = @embedFile("ai_templates/zengy-assets-scenes.md") },
    .{ .name = "zengy-animation", .bytes = @embedFile("ai_templates/zengy-animation.md") },
    .{ .name = "zengy-input-platform", .bytes = @embedFile("ai_templates/zengy-input-platform.md") },
    .{ .name = "zengy-audio", .bytes = @embedFile("ai_templates/zengy-audio.md") },
    .{ .name = "zengy-scripting", .bytes = @embedFile("ai_templates/zengy-scripting.md") },
    .{ .name = "zengy-native-abi", .bytes = @embedFile("ai_templates/zengy-native-abi.md") },
    .{ .name = "zengy-navigation-character", .bytes = @embedFile("ai_templates/zengy-navigation-character.md") },
    .{ .name = "zengy-testing", .bytes = @embedFile("ai_templates/zengy-testing.md") },
    .{ .name = "zengy-distribution", .bytes = @embedFile("ai_templates/zengy-distribution.md") },
};
const guidance = @embedFile("ai_templates/AGENTS.md");

const State = enum { missing, current, modified };

fn fileState(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, expected: []const u8) !State {
    const bytes = dir.readFileAlloc(io, name, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    defer allocator.free(bytes);
    return if (std.mem.eql(u8, bytes, expected)) .current else .modified;
}

// Open each directory component without following symbolic links.
fn openOrCreate(io: std.Io, dir: std.Io.Dir, name: []const u8, create: bool) !?std.Io.Dir {
    if (create) dir.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return dir.openDir(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => if (!create) null else return err,
        else => return err,
    };
}

fn writeMissing(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, expected: []const u8) !bool {
    switch (try fileState(allocator, io, dir, name, expected)) {
        .current => return true,
        .modified => {
            std.debug.print("Preserved user-modified file: {s}\n", .{name});
            return false;
        },
        .missing => {},
    }
    // Exclusive creation also refuses existing symlinks and concurrent writers.
    const file = try dir.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, expected);
    return true;
}

/// Install bundled guidance into a game/package root. No network or agent execution.
pub fn installAt(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false });
    defer dir.close(io);
    const agents = (try openOrCreate(io, dir, ".agents", true)).?;
    defer agents.close(io);
    const skill_dir = (try openOrCreate(io, agents, "skills", true)).?;
    defer skill_dir.close(io);
    var conflicts: usize = 0;
    for (skills) |skill| {
        const target = (try openOrCreate(io, skill_dir, skill.name, true)).?;
        defer target.close(io);
        if (!try writeMissing(allocator, io, target, "SKILL.md", skill.bytes)) {
            std.debug.print("Skill requires manual merge: {s}\n", .{skill.name});
            conflicts += 1;
        }
    }
    if (!try writeMissing(allocator, io, dir, "AGENTS.md", guidance)) {
        if (!try writeMissing(allocator, io, dir, "AGENTS.zengy.md", guidance)) conflicts += 1;
        std.debug.print("Existing AGENTS.md preserved. Review AGENTS.zengy.md and merge its guidance manually.\n", .{});
        conflicts += 1;
    }
    std.debug.print("Zengy AI guidance installed: {d} skills; {d} conflicts or manual merges.\n", .{ skills.len, conflicts });
}

fn status(allocator: std.mem.Allocator, io: std.Io) !void {
    const cwd = std.Io.Dir.cwd();
    std.debug.print("AGENTS.md: {s}\n", .{@tagName(try fileState(allocator, io, cwd, "AGENTS.md", guidance))});
    const agents = try openOrCreate(io, cwd, ".agents", false);
    defer if (agents) |dir| dir.close(io);
    const skill_dir = if (agents) |dir| try openOrCreate(io, dir, "skills", false) else null;
    defer if (skill_dir) |dir| dir.close(io);
    for (skills) |skill| {
        const target = if (skill_dir) |dir| try openOrCreate(io, dir, skill.name, false) else null;
        defer if (target) |dir| dir.close(io);
        const state = if (target) |dir| try fileState(allocator, io, dir, "SKILL.md", skill.bytes) else .missing;
        std.debug.print("{s}: {s}\n", .{ skill.name, @tagName(state) });
    }
}

pub fn dispatch(init: std.process.Init, args: anytype) !void {
    const action = args.next() orelse return error.MissingAiAction;
    if (args.next() != null) return error.InvalidAiArguments;
    if (std.mem.eql(u8, action, "list")) {
        for (skills) |skill| std.debug.print("{s}\n", .{skill.name});
        return;
    }
    if ((try project.managedProfile(init.gpa, init.io)) == null and !process.cwdFileExists(init.io, "zengy.toml")) return error.ZengyProjectRequired;
    if (std.mem.eql(u8, action, "install")) return installAt(init.gpa, init.io, ".");
    if (std.mem.eql(u8, action, "status")) return status(init.gpa, init.io);
    return error.UnknownAiAction;
}
