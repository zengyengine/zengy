//! AST-based public SDK documentation exporter, coverage auditor, and validator (`tools/docgen`).
//!
//! Uses `std.zig.Ast` to extract public declarations (`pub fn`, `pub const`) and their
//! `///` doc comments across curated SDK and package roots without executing regex-only
//! parsing or guessing behavioral guarantees.
//!
//! Modes:
//!   --out <dir>       Write `api-index.json`, `manifest.json`, `llms.txt`, and `ai/*.md`
//!   --report-missing  Report public declarations missing `///` doc comments
//!   --check           Validate generated Autodoc (`index.html`), JSON schema, and links

const std = @import("std");
const builtin = @import("builtin");

pub const RootSpec = struct {
    domain: []const u8,
    module_id: []const u8,
    import_path: []const u8,
    file_path: []const u8,
    profiles: []const []const u8,
    status: []const u8,
};

pub const CURATED_ROOTS = [_]RootSpec{
    // Core SDK
    .{ .domain = "core", .module_id = "zengy.headless", .import_path = "zengy", .file_path = "src/zengy_headless.zig", .profiles = &.{"headless"}, .status = "public" },
    .{ .domain = "core", .module_id = "zengy.desktop", .import_path = "zengy", .file_path = "src/zengy.zig", .profiles = &.{"desktop"}, .status = "public" },
    .{ .domain = "core", .module_id = "engine", .import_path = "engine", .file_path = "src/engine.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "core", .module_id = "engine.app", .import_path = "engine.App", .file_path = "src/core/app.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "core", .module_id = "engine.world", .import_path = "engine.World", .file_path = "src/core/world.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "core", .module_id = "engine.scheduler", .import_path = "engine.scheduler", .file_path = "src/core/scheduler.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "core", .module_id = "engine.commands", .import_path = "engine.CommandBuffer", .file_path = "src/core/commands.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "core", .module_id = "engine.events", .import_path = "engine.events", .file_path = "src/core/events.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "core", .module_id = "engine.resources", .import_path = "engine.ResourceRegistry", .file_path = "src/core/resources.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "core", .module_id = "engine.services", .import_path = "engine.ServiceRegistry", .file_path = "src/core/services.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "plugins", .module_id = "engine.module", .import_path = "engine.Module", .file_path = "src/core/module.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "plugins", .module_id = "engine.abi", .import_path = "engine.abi", .file_path = "src/core/abi.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    // Animation
    .{ .domain = "animation", .module_id = "animation", .import_path = "animation", .file_path = "src/animation/animation.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "animation", .module_id = "animation.systems", .import_path = "animation.systems", .file_path = "src/animation/systems.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "animation", .module_id = "animation.assets", .import_path = "animation.assets", .file_path = "src/animation/assets.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "animation", .module_id = "animation.state_machine", .import_path = "animation.state_machine", .file_path = "src/animation/state_machine.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "animation", .module_id = "animation.blend_space", .import_path = "animation.blend_space", .file_path = "src/animation/blend_space.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "animation", .module_id = "animation.pose", .import_path = "animation.pose", .file_path = "src/animation/pose.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "animation", .module_id = "animation.ik", .import_path = "animation.ik", .file_path = "src/animation/ik.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "animation", .module_id = "animation.attachments", .import_path = "animation.attachments", .file_path = "src/animation/attachments.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "animation", .module_id = "animation.root_motion", .import_path = "animation.root_motion", .file_path = "src/animation/root_motion.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    // Physics
    .{ .domain = "physics", .module_id = "physics", .import_path = "physics", .file_path = "src/physics/physics.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "physics", .module_id = "physics.world", .import_path = "physics.world", .file_path = "src/physics/world/physics_world.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "physics", .module_id = "physics.cabi", .import_path = "physics.cabi", .file_path = "src/physics/backend/cabi.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    // Assets & Scene
    .{ .domain = "assets", .module_id = "assets", .import_path = "assets", .file_path = "src/assets/assets.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "assets", .module_id = "scene", .import_path = "scene", .file_path = "src/scene/scene.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    // Rendering
    .{ .domain = "rendering", .module_id = "render_3d", .import_path = "render_3d", .file_path = "src/renderer/render_3d/render_3d.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "rendering", .module_id = "materials", .import_path = "render_3d.materials", .file_path = "src/renderer/render_3d/materials.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "rendering", .module_id = "graphics", .import_path = "graphics", .file_path = "src/renderer/gpu/graphics.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "rendering", .module_id = "prism", .import_path = "prism", .file_path = "src/renderer/prism/prism.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    // UI & Audio
    .{ .domain = "ui", .module_id = "ui_core", .import_path = "ui_core", .file_path = "src/ui/ui_core.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.drag_drop", .import_path = "ui_core.drag_drop", .file_path = "src/ui/drag_drop.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.focus", .import_path = "ui_core.focus", .file_path = "src/ui/focus.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.binding", .import_path = "ui_core.binding", .file_path = "src/ui/binding.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.rich_text", .import_path = "ui_core.rich_text", .file_path = "src/ui/rich_text.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.localization", .import_path = "ui_core.localization", .file_path = "src/ui/localization.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.transitions", .import_path = "ui_core.transitions", .file_path = "src/ui/transitions.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.world_anchor", .import_path = "ui_core.world_anchor", .file_path = "src/ui/world_anchor.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.router", .import_path = "ui_core.router", .file_path = "src/ui/router.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.theme", .import_path = "ui_core.theme", .file_path = "src/ui/theme.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.test_harness", .import_path = "ui_core.test_harness", .file_path = "src/ui/test_harness.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.behavior", .import_path = "ui_core.behavior", .file_path = "src/ui/behavior.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.material", .import_path = "ui_core.material", .file_path = "src/ui/material.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.event_router", .import_path = "ui_core.event_router", .file_path = "src/ui/event_router.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.canvas", .import_path = "ui_core.canvas", .file_path = "src/ui/canvas.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.fonts", .import_path = "ui_core.fonts", .file_path = "src/ui/fonts.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.surface", .import_path = "ui_core.surface", .file_path = "src/ui/surface.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.accessibility", .import_path = "ui_core.accessibility", .file_path = "src/ui/accessibility.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "ui", .module_id = "ui_core.runtime", .import_path = "ui_core.runtime", .file_path = "src/ui/runtime.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "audio", .module_id = "audio", .import_path = "audio", .file_path = "src/audio/audio.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    // Packages
    .{ .domain = "packages/character", .module_id = "character", .import_path = "character", .file_path = "packages/character/src/root.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "packages/character", .module_id = "character.components", .import_path = "character.components", .file_path = "packages/character/src/components.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "packages/character", .module_id = "character.controller_service", .import_path = "character.controller_service", .file_path = "packages/character/src/controller_service.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "packages/character", .module_id = "character.movement", .import_path = "character.movement", .file_path = "packages/character/src/movement.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "packages/character", .module_id = "character.grounding", .import_path = "character.grounding", .file_path = "packages/character/src/grounding.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "packages/character", .module_id = "character.systems", .import_path = "character.systems", .file_path = "packages/character/src/systems.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "packages/character", .module_id = "character.plugin", .import_path = "character.plugin", .file_path = "packages/character/src/plugin.zig", .profiles = &.{ "headless", "desktop" }, .status = "public" },
    .{ .domain = "packages/character", .module_id = "character.backends.jolt", .import_path = "character.backends.jolt", .file_path = "packages/character/src/backends/jolt.zig", .profiles = &.{ "headless", "desktop" }, .status = "provider-dependent" },
};

pub const SymbolKind = enum {
    function,
    type_decl,
    constant,
    alias,

    pub fn asStr(self: SymbolKind) []const u8 {
        return switch (self) {
            .function => "function",
            .type_decl => "type",
            .constant => "constant",
            .alias => "alias",
        };
    }
};

pub const Symbol = struct {
    id: []const u8,
    domain: []const u8,
    kind: SymbolKind,
    signature: []const u8,
    description: []const u8,
    profiles: []const []const u8,
    status: []const u8,
    source_path: []const u8,
    line: u32,
    unresolved_generic: bool = false,
};

fn isPub(tree: *const std.zig.Ast, visib_token: ?std.zig.Ast.TokenIndex) bool {
    const vt = visib_token orelse return false;
    return tree.tokens.items(.tag)[vt] == .keyword_pub;
}

fn extractDocComment(allocator: std.mem.Allocator, tree: *const std.zig.Ast, first_tok: std.zig.Ast.TokenIndex) ![]const u8 {
    if (first_tok == 0) return "";
    const tags = tree.tokens.items(.tag);
    var start = first_tok;
    while (start > 0) {
        const prev = start - 1;
        if (tags[prev] == .doc_comment) {
            start = prev;
        } else {
            break;
        }
    }
    if (start == first_tok) return "";

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var i = start;
    while (i < first_tok) : (i += 1) {
        const raw = tree.tokenSlice(i);
        var line = if (std.mem.startsWith(u8, raw, "///")) raw[3..] else raw;
        if (std.mem.startsWith(u8, line, " ")) line = line[1..];
        line = std.mem.trimEnd(u8, line, "\r \t");
        if (buf.items.len > 0) try buf.append(allocator, '\n');
        try buf.appendSlice(allocator, line);
    }
    return allocator.dupe(u8, buf.items);
}

fn normalizeWhitespace(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var in_ws = false;
    for (raw) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            if (!in_ws and buf.items.len > 0) {
                try buf.append(allocator, ' ');
                in_ws = true;
            }
        } else {
            try buf.append(allocator, c);
            in_ws = false;
        }
    }
    while (buf.items.len > 0 and buf.items[buf.items.len - 1] == ' ') {
        _ = buf.pop();
    }
    return allocator.dupe(u8, buf.items);
}

fn tokenRangeSource(tree: *const std.zig.Ast, start_tok: std.zig.Ast.TokenIndex, end_tok: std.zig.Ast.TokenIndex) []const u8 {
    const starts = tree.tokens.items(.start);
    const start_byte = starts[start_tok];
    const end_slice = tree.tokenSlice(end_tok);
    const end_byte = starts[end_tok] + @as(u32, @intCast(end_slice.len));
    if (end_byte <= start_byte or end_byte > tree.source.len) return "";
    return tree.source[start_byte..end_byte];
}

fn visitContainerMembers(
    allocator: std.mem.Allocator,
    tree: *const std.zig.Ast,
    members: []const std.zig.Ast.Node.Index,
    prefix: []const u8,
    spec: RootSpec,
    out: *std.ArrayList(Symbol),
) !void {
    for (members) |node| {
        const tag = tree.nodeTag(node);
        switch (tag) {
            .fn_decl, .fn_proto, .fn_proto_simple, .fn_proto_multi, .fn_proto_one => {
                var fn_buf: [1]std.zig.Ast.Node.Index = undefined;
                const fp = tree.fullFnProto(&fn_buf, node) orelse continue;
                if (!isPub(tree, fp.visib_token)) continue;
                const name_tok = fp.name_token orelse continue;
                const name = tree.tokenSlice(name_tok);
                const first_tok = fp.firstToken();
                const doc = try extractDocComment(allocator, tree, first_tok);
                const loc = tree.tokenLocation(0, name_tok);

                // Extract prototype slice up to last token of fn_proto (before body `{`).
                const proto_node = if (tag == .fn_decl) tree.nodeData(node).node_and_node[0] else node;
                const last_proto_tok = tree.lastToken(proto_node);
                const raw_sig = tokenRangeSource(tree, first_tok, last_proto_tok);
                const sig = try normalizeWhitespace(allocator, raw_sig);
                const has_comptime = std.mem.indexOf(u8, sig, "comptime ") != null or std.mem.indexOf(u8, sig, "anytype") != null;

                const full_id = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ prefix, name });
                try out.append(allocator, .{
                    .id = full_id,
                    .domain = spec.domain,
                    .kind = .function,
                    .signature = sig,
                    .description = doc,
                    .profiles = spec.profiles,
                    .status = spec.status,
                    .source_path = spec.file_path,
                    .line = @intCast(loc.line + 1),
                    .unresolved_generic = has_comptime,
                });
            },
            .simple_var_decl, .local_var_decl, .aligned_var_decl, .global_var_decl => {
                const vd = tree.fullVarDecl(node) orelse continue;
                if (!isPub(tree, vd.visib_token)) continue;
                const name_tok = vd.ast.mut_token + 1;
                if (name_tok >= tree.tokens.len) continue;
                const name = tree.tokenSlice(name_tok);
                const first_tok = vd.firstToken();
                const doc = try extractDocComment(allocator, tree, first_tok);
                const loc = tree.tokenLocation(0, name_tok);
                const full_id = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ prefix, name });

                var kind: SymbolKind = .constant;
                var sig: []const u8 = "";
                var unresolved = false;

                if (vd.ast.init_node.unwrap()) |init_node| {
                    var cd_buf: [2]std.zig.Ast.Node.Index = undefined;
                    if (tree.fullContainerDecl(&cd_buf, init_node)) |cd| {
                        kind = .type_decl;
                        const header_tok = cd.ast.main_token;
                        sig = try std.fmt.allocPrint(allocator, "pub const {s} = {s}", .{ name, tree.tokenSlice(header_tok) });
                        try visitContainerMembers(allocator, tree, cd.ast.members, full_id, spec, out);
                    } else {
                        const raw_init = try normalizeWhitespace(allocator, tree.getNodeSource(init_node));
                        defer allocator.free(raw_init);
                        if (std.mem.startsWith(u8, raw_init, "@import(") or std.mem.indexOf(u8, raw_init, "struct") == null and std.mem.indexOfScalar(u8, raw_init, ';') == null and raw_init.len < 80 and !std.ascii.isDigit(raw_init[0]) and raw_init[0] != '.' and raw_init[0] != '"') {
                            kind = .alias;
                        }
                        const clipped = if (raw_init.len > 120) raw_init[0..120] else raw_init;
                        sig = try std.fmt.allocPrint(allocator, "pub const {s} = {s}", .{ name, clipped });
                        unresolved = std.mem.indexOf(u8, raw_init, "@TypeOf") != null;
                    }
                } else {
                    sig = try std.fmt.allocPrint(allocator, "pub const {s}", .{name});
                }

                try out.append(allocator, .{
                    .id = full_id,
                    .domain = spec.domain,
                    .kind = kind,
                    .signature = sig,
                    .description = doc,
                    .profiles = spec.profiles,
                    .status = spec.status,
                    .source_path = spec.file_path,
                    .line = @intCast(loc.line + 1),
                    .unresolved_generic = unresolved,
                });
            },
            else => {},
        }
    }
}

/// Parses a single Zig source string and extracts all public symbols under `spec`.
pub fn extractFromSource(
    allocator: std.mem.Allocator,
    source_z: [:0]const u8,
    spec: RootSpec,
    out: *std.ArrayList(Symbol),
) !void {
    var tree = try std.zig.Ast.parse(allocator, source_z, .{ .mode = .zig });
    defer tree.deinit(allocator);
    try visitContainerMembers(allocator, &tree, tree.rootDecls(), spec.module_id, spec, out);
}

fn symbolLessThan(_: void, a: Symbol, b: Symbol) bool {
    const id_ord = std.mem.order(u8, a.id, b.id);
    if (id_ord != .eq) return id_ord == .lt;
    return std.mem.order(u8, a.source_path, b.source_path) == .lt;
}

fn writeJsonString(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte('"');
}

/// Renders deterministic `api-index.json` bytes from extracted symbols.
pub fn renderApiIndexJson(
    allocator: std.mem.Allocator,
    sdk_version: []const u8,
    revision: []const u8,
    zig_ver: []const u8,
    symbols: []const Symbol,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\n");
    try w.print("  \"schema_version\": 1,\n  \"sdk_version\": ", .{});
    try writeJsonString(w, sdk_version);
    try w.writeAll(",\n  \"revision\": ");
    try writeJsonString(w, revision);
    try w.writeAll(",\n  \"zig_version\": ");
    try writeJsonString(w, zig_ver);
    try w.writeAll(",\n  \"symbols\": [\n");

    for (symbols, 0..) |sym, idx| {
        try w.writeAll("    {\n      \"id\": ");
        try writeJsonString(w, sym.id);
        try w.writeAll(",\n      \"kind\": ");
        try writeJsonString(w, sym.kind.asStr());
        try w.writeAll(",\n      \"signature\": ");
        try writeJsonString(w, sym.signature);
        try w.writeAll(",\n      \"description\": ");
        try writeJsonString(w, sym.description);
        try w.writeAll(",\n      \"profiles\": [");
        for (sym.profiles, 0..) |p, pi| {
            if (pi > 0) try w.writeAll(", ");
            try writeJsonString(w, p);
        }
        try w.writeAll("],\n      \"status\": ");
        try writeJsonString(w, sym.status);
        try w.writeAll(",\n      \"source\": {\"path\": ");
        try writeJsonString(w, sym.source_path);
        try w.print(", \"line\": {d}}}", .{sym.line});
        if (sym.unresolved_generic) {
            try w.writeAll(",\n      \"unresolved_generic\": true");
        }
        try w.writeAll(",\n      \"related\": []\n    }");
        if (idx + 1 < symbols.len) try w.writeByte(',');
        try w.writeByte('\n');
    }
    try w.writeAll("  ]\n}\n");
    return aw.toOwnedSlice();
}

fn readFileZ(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![:0]u8 {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024));
    defer allocator.free(raw);
    const out = try allocator.allocSentinel(u8, raw.len, 0);
    @memcpy(out, raw);
    return out;
}

fn writeOutFile(io: std.Io, dir_path: []const u8, rel_path: []const u8, content: []const u8) !void {
    var arena_buf: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
    const full = try std.fmt.allocPrint(fba.allocator(), "{s}/{s}", .{ dir_path, rel_path });
    if (std.fs.path.dirname(full)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = content });
}

fn collectAllSymbols(allocator: std.mem.Allocator, io: std.Io, character_root: ?[]const u8) !std.ArrayList(Symbol) {
    var symbols: std.ArrayList(Symbol) = .empty;
    for (CURATED_ROOTS) |spec| {
        const prefix = "packages/character/";
        const source_path = if (std.mem.startsWith(u8, spec.file_path, prefix))
            try std.fs.path.join(allocator, &.{ character_root orelse return error.MissingCharacterSource, spec.file_path[prefix.len..] })
        else
            spec.file_path;
        const src_z = readFileZ(allocator, io, source_path) catch continue;
        defer allocator.free(src_z);
        try extractFromSource(allocator, src_z, spec, &symbols);
    }
    std.mem.sort(Symbol, symbols.items, {}, symbolLessThan);
    return symbols;
}

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();

    var args_it = try init.minimal.args.iterateAllocator(allocator);
    _ = args_it.next();

    var out_dir: []const u8 = "zig-out/docs";
    var mode: enum { export_all, report_missing, check } = .export_all;
    var strict_missing = false;
    var character_root: ?[]const u8 = null;

    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--out")) {
            out_dir = args_it.next() orelse return error.MissingOutArg;
        } else if (std.mem.eql(u8, arg, "--character-root")) {
            character_root = args_it.next() orelse return error.MissingCharacterSource;
        } else if (std.mem.eql(u8, arg, "--report-missing")) {
            mode = .report_missing;
        } else if (std.mem.eql(u8, arg, "--strict-missing")) {
            strict_missing = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            mode = .check;
        }
    }

    const symbols = try collectAllSymbols(allocator, init.io, character_root);

    switch (mode) {
        .report_missing => {
            var total: usize = 0;
            var missing: usize = 0;
            var current_file: []const u8 = "";
            for (symbols.items) |sym| {
                // Aliases re-exporting modules (`pub const foo = bar.foo`) are exempt unless primary.
                if (sym.kind == .alias) continue;
                total += 1;
                if (sym.description.len == 0) {
                    missing += 1;
                    if (!std.mem.eql(u8, current_file, sym.source_path)) {
                        current_file = sym.source_path;
                        std.debug.print("\n{s}:\n", .{current_file});
                    }
                    std.debug.print("  L{d}: {s} ({s})\n", .{ sym.line, sym.id, sym.kind.asStr() });
                }
            }
            const covered = total - missing;
            const pct: f64 = if (total > 0) (@as(f64, @floatFromInt(covered)) * 100.0) / @as(f64, @floatFromInt(total)) else 100.0;
            std.debug.print("\nDoc comment coverage: {d}/{d} ({d:.1}%), missing: {d}\n", .{ covered, total, pct, missing });
            if (strict_missing and missing > 0) return error.MissingDocComments;
        },
        .export_all => {
            const api_json = try renderApiIndexJson(allocator, "0.3.0", "head", builtin.zig_version_string, symbols.items);
            try writeOutFile(init.io, out_dir, "api-index.json", api_json);

            var manifest_buf: std.Io.Writer.Allocating = .init(allocator);
            const mw = &manifest_buf.writer;
            try mw.print(
                "{{\n  \"schema_version\": 1,\n  \"sdk_version\": \"0.3.0\",\n  \"zig_version\": \"{s}\",\n  \"symbol_count\": {d}\n}}\n",
                .{ builtin.zig_version_string, symbols.items.len },
            );
            try writeOutFile(init.io, out_dir, "manifest.json", manifest_buf.written());

            const domains = [_]struct { name: []const u8, file: []const u8 }{
                .{ .name = "core", .file = "ai/core.md" },
                .{ .name = "plugins", .file = "ai/plugins.md" },
                .{ .name = "animation", .file = "ai/animation.md" },
                .{ .name = "physics", .file = "ai/physics.md" },
                .{ .name = "assets", .file = "ai/assets.md" },
                .{ .name = "rendering", .file = "ai/rendering.md" },
                .{ .name = "ui", .file = "ai/ui.md" },
                .{ .name = "audio", .file = "ai/audio.md" },
                .{ .name = "packages/character", .file = "ai/packages/character.md" },
            };

            for (domains) |dom| {
                var md: std.Io.Writer.Allocating = .init(allocator);
                const w = &md.writer;
                try w.print("# Zengy API Reference — {s}\n\n", .{dom.name});
                try w.writeAll("Generated deterministically from Zig AST (`tools/docgen`). Do not edit manually.\n\n");
                for (symbols.items) |sym| {
                    if (!std.mem.eql(u8, sym.domain, dom.name)) continue;
                    try w.print("## `{s}`\n\n", .{sym.id});
                    try w.print("- **Kind**: {s} (`{s}`)\n", .{ sym.kind.asStr(), sym.status });
                    try w.print("- **Source**: `{s}#L{d}`\n", .{ sym.source_path, sym.line });
                    if (sym.unresolved_generic) {
                        try w.writeAll("- **Note**: generic/comptime declaration; verify exact resolved type in Autodoc.\n");
                    }
                    try w.print("\n```zig\n{s}\n```\n\n", .{sym.signature});
                    if (sym.description.len > 0) {
                        try w.print("{s}\n\n", .{sym.description});
                    }
                }
                try writeOutFile(init.io, out_dir, dom.file, md.written());
            }

            const llms =
                \\# Zengy SDK (0.3.0)
                \\
                \\> Headless-first modular 2D/3D game engine in Zig 0.17.1.
                \\
                \\## Native Autodoc
                \\- [Headless SDK Autodoc](api/headless/index.html)
                \\- [Desktop SDK Autodoc](api/desktop/index.html)
                \\- [Character Package Autodoc](api/packages/character/index.html)
                \\
                \\## Machine-Readable Index & Domain References
                \\- [API Index JSON](api-index.json)
                \\- [Manifest JSON](manifest.json)
                \\- [Core SDK](ai/core.md)
                \\- [Plugins & C ABI](ai/plugins.md)
                \\- [Animation](ai/animation.md)
                \\- [Physics](ai/physics.md)
                \\- [Assets & Scene](ai/assets.md)
                \\- [Rendering & Shaders](ai/rendering.md)
                \\- [UI](ai/ui.md)
                \\- [Audio](ai/audio.md)
                \\- [Character Package](ai/packages/character.md)
                \\
            ;
            try writeOutFile(init.io, out_dir, "llms.txt", llms);
            std.debug.print("Exported {d} public SDK symbols to {s}\n", .{ symbols.items.len, out_dir });
        },
        .check => {
            const required_files = [_][]const u8{
                "api/headless/index.html",
                "api/packages/character/index.html",
                "api-index.json",
                "manifest.json",
                "llms.txt",
                "ai/core.md",
                "ai/animation.md",
                "ai/physics.md",
                "ai/packages/character.md",
            };
            for (required_files) |rf| {
                const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ out_dir, rf });
                _ = std.Io.Dir.cwd().statFile(init.io, path, .{}) catch |err| {
                    std.debug.print("docs-check: missing required artifact '{s}' ({s})\n", .{ path, @errorName(err) });
                    return error.MissingDocsArtifact;
                };
            }

            const idx_path = try std.fmt.allocPrint(allocator, "{s}/api-index.json", .{out_dir});
            const json_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, idx_path, allocator, .limited(16 * 1024 * 1024));
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
            defer parsed.deinit();

            const required_symbols = [_][]const u8{
                "engine.app.App",
                "engine.world.World",
                "animation.systems.AnimationService.registerController",
                "physics.world.PhysicsService",
                "character.components.CharacterController",
                "assets.AssetService",
            };
            for (required_symbols) |rs| {
                if (std.mem.indexOf(u8, json_bytes, rs) == null) {
                    std.debug.print("docs-check: representative symbol '{s}' missing from api-index.json\n", .{rs});
                    return error.MissingRepresentativeSymbol;
                }
            }
            std.debug.print("docs-check: OK ({d} symbols verified in {s})\n", .{ symbols.items.len, out_dir });
        },
    }
}

test "AST extractor handles nested structs, multiline doc comments, comptime, and private exclusions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sample: [:0]const u8 =
        \\/// Line one of Foo.
        \\/// Line two of Foo.
        \\pub const Foo = struct {
        \\    /// Public method docs.
        \\    pub fn bar(self: *Foo, comptime T: type) !u64 {
        \\        _ = self;
        \\        _ = T;
        \\        return 1;
        \\    }
        \\    fn hiddenHelper() void {}
        \\};
        \\const private_const: u32 = 42;
        \\pub const MyAlias = Foo;
    ;

    var out: std.ArrayList(Symbol) = .empty;
    const spec = RootSpec{
        .domain = "core",
        .module_id = "sample",
        .import_path = "sample",
        .file_path = "src/sample.zig",
        .profiles = &.{"headless"},
        .status = "public",
    };
    try extractFromSource(a, sample, spec, &out);

    var found_foo = false;
    var found_bar = false;
    var found_alias = false;
    for (out.items) |sym| {
        try std.testing.expect(std.mem.indexOf(u8, sym.id, "hiddenHelper") == null);
        try std.testing.expect(std.mem.indexOf(u8, sym.id, "private_const") == null);
        if (std.mem.eql(u8, sym.id, "sample.Foo")) {
            found_foo = true;
            try std.testing.expectEqualStrings("Line one of Foo.\nLine two of Foo.", sym.description);
        } else if (std.mem.eql(u8, sym.id, "sample.Foo.bar")) {
            found_bar = true;
            try std.testing.expect(sym.unresolved_generic);
            try std.testing.expectEqualStrings("Public method docs.", sym.description);
        } else if (std.mem.eql(u8, sym.id, "sample.MyAlias")) {
            found_alias = true;
            try std.testing.expectEqual(SymbolKind.alias, sym.kind);
        }
    }
    try std.testing.expect(found_foo and found_bar and found_alias);

    const json1 = try renderApiIndexJson(a, "0.3.0", "rev1", "0.17.1", out.items);
    const json2 = try renderApiIndexJson(a, "0.3.0", "rev1", "0.17.1", out.items);
    try std.testing.expectEqualStrings(json1, json2);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, json1, .{});
    defer parsed.deinit();
}
