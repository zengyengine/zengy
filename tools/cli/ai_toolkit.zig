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
const Record = struct { path: []const u8, sha256: []const u8 };
const Receipt = struct { schema_version: u32 = 1, files: []const Record = &.{} };
const receipt_name = "ai-manifest.json";

fn digest(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn readOptional(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) !?[]const u8 {
    // Refuse links rather than adopting content from outside the project.
    const handle = dir.openFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer handle.close(io);
    return try dir.readFileAlloc(io, name, allocator, .limited(1024 * 1024));
}

fn fileState(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, expected: []const u8) !State {
    const bytes = (try readOptional(allocator, io, dir, name)) orelse return .missing;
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

fn readReceipt(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !Receipt {
    const bytes = (try readOptional(a, io, dir, receipt_name)) orelse return .{};
    const receipt = try std.json.parseFromSliceLeaky(Receipt, a, bytes, .{ .allocate = .alloc_always });
    if (receipt.schema_version != 1 or receipt.files.len > 256) return error.InvalidAiReceipt;
    for (receipt.files, 0..) |record, index| {
        if (record.sha256.len != 64) return error.InvalidAiReceipt;
        for (record.sha256) |c| if (!std.ascii.isHex(c)) return error.InvalidAiReceipt;
        for (receipt.files[0..index]) |previous| if (std.mem.eql(u8, previous.path, record.path)) return error.InvalidAiReceipt;
    }
    return receipt;
}

fn findRecord(records: []const Record, path: []const u8) ?usize {
    for (records, 0..) |record, index| {
        if (std.mem.eql(u8, record.path, path)) return index;
    }
    return null;
}

fn replaceFile(io: std.Io, dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn ensureFile(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, path: []const u8, expected: []const u8, records: *std.ArrayList(Record), update: bool) !bool {
    const previous = findRecord(records.items, path);
    if (try readOptional(a, io, dir, name)) |bytes| {
        if (!std.mem.eql(u8, bytes, expected)) {
            const actual = digest(bytes);
            const owned = if (previous) |index| std.mem.eql(u8, records.items[index].sha256, &actual) else false;
            if (!update or !owned) {
                std.debug.print("Preserved user-modified or unowned file: {s}\n", .{path});
                return false;
            }
            try replaceFile(io, dir, name, expected);
        }
    } else {
        const file = try dir.createFile(io, name, .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, expected);
    }
    const expected_digest = digest(expected);
    const record: Record = .{ .path = path, .sha256 = try a.dupe(u8, &expected_digest) };
    if (previous) |index| records.items[index] = record else try records.append(a, record);
    return true;
}

fn validSkill(name: []const u8) bool {
    for (skills) |skill| if (std.mem.eql(u8, skill.name, name)) return true;
    return false;
}

fn installSelected(allocator: std.mem.Allocator, io: std.Io, root: []const u8, selection: ?[]const u8, update: bool) !void {
    if (selection) |name| if (!validSkill(name)) return error.UnknownAiSkill;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false });
    defer dir.close(io);
    const metadata = (try openOrCreate(io, dir, ".zengy", true)).?;
    defer metadata.close(io);
    const old = try readReceipt(a, io, metadata);
    var records: std.ArrayList(Record) = .empty;
    try records.appendSlice(a, old.files);
    const agents = (try openOrCreate(io, dir, ".agents", true)).?;
    defer agents.close(io);
    const skill_dir = (try openOrCreate(io, agents, "skills", true)).?;
    defer skill_dir.close(io);
    var conflicts: usize = 0;
    var installed: usize = 0;
    for (skills) |skill| {
        if (selection) |selected| {
            if (!std.mem.eql(u8, selected, skill.name)) continue;
        }
        const path = try std.fmt.allocPrint(a, ".agents/skills/{s}/SKILL.md", .{skill.name});
        // Updating a subset installation does not silently install all other skills.
        if (update and selection == null and findRecord(records.items, path) == null) {
            const existing = try openOrCreate(io, skill_dir, skill.name, false);
            if (existing) |folder| {
                folder.close(io);
            } else continue;
        }
        const target = (try openOrCreate(io, skill_dir, skill.name, true)).?;
        defer target.close(io);
        if (try ensureFile(a, io, target, "SKILL.md", path, skill.bytes, &records, update)) {
            installed += 1;
        } else conflicts += 1;
    }
    if (!try ensureFile(a, io, dir, "AGENTS.md", "AGENTS.md", guidance, &records, update)) {
        if (!try ensureFile(a, io, dir, "AGENTS.zengy.md", "AGENTS.zengy.md", guidance, &records, update)) conflicts += 1;
        std.debug.print("Existing AGENTS.md preserved. Review AGENTS.zengy.md and merge its guidance manually.\n", .{});
        conflicts += 1;
    }
    const receipt: Receipt = .{ .files = records.items };
    const bytes = try std.json.Stringify.valueAlloc(a, receipt, .{ .whitespace = .indent_2 });
    try replaceFile(io, metadata, receipt_name, bytes);
    std.debug.print("Zengy AI guidance: {d} skills current; {d} conflicts or manual merges.\n", .{ installed, conflicts });
}

/// Install all bundled guidance into a new game/package root.
pub fn installAt(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    return installSelected(allocator, io, root, null, false);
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
    const install = std.mem.eql(u8, action, "install");
    const update = std.mem.eql(u8, action, "update");
    var selected: ?[]const u8 = null;
    if (args.next()) |flag| {
        if ((!install and !update) or !std.mem.eql(u8, flag, "--skill")) return error.InvalidAiArguments;
        selected = args.next() orelse return error.MissingAiSkill;
        if (args.next() != null) return error.InvalidAiArguments;
        if (!validSkill(selected.?)) return error.UnknownAiSkill;
    }
    if (std.mem.eql(u8, action, "list")) {
        for (skills) |skill| std.debug.print("{s}\n", .{skill.name});
        return;
    }
    if ((try project.managedProfile(init.gpa, init.io)) == null and !process.cwdFileExists(init.io, "zengy.toml")) return error.ZengyProjectRequired;
    if (std.mem.eql(u8, action, "status")) return status(init.gpa, init.io);
    if (!install and !update) return error.UnknownAiAction;
    const operation = @import("project_operation.zig");
    const metadata = (try openOrCreate(init.io, std.Io.Dir.cwd(), ".zengy", true)).?;
    metadata.close(init.io);
    try operation.acquire(init.io);
    defer operation.release(init.io);
    try operation.recover(init.gpa, init.io);
    return installSelected(init.gpa, init.io, ".", selected, update);
}
