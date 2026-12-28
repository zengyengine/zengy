//! Themes as JSON files that designers can edit while the application runs.
//!
//! ```json
//! {
//!   "version": 1,
//!   "base": "dark",
//!   "accent": "#d96c2c",
//!   "custom": { "brand": "#ff7a00" },
//!   "semantic": { "text_default": "#e6e8ec" },
//!   "levels": { "floating": { "surface_menu": "#202228" } },
//!   "tokens": { "button_bg": "$brand", "field_bg": "semantic.surface_menu" },
//!   "metrics": { "row_height": 28, "corner_radius": 4 },
//!   "styles": { "button": { "radius": 8, "hover": { "bg": "token.button_primary_bg" } } },
//!   "classes": { "danger": { "text_input": { "border": "#c03030" } } }
//! }
//! ```
//!
//! Every key except `version` is optional. Colours are `#RGB`, `#RRGGBB`, `#RRGGBBAA`, an array of
//! three or four components in `[0, 1]`, `$name` for an entry of `custom`, and inside styles also
//! `token.name` and `semantic.name`. Keys of a part are the fields of `Patch`, for the normal
//! state, and the other states of `PartStyle`. Unknown names are errors, so typing mistakes show.

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const theme = @import("theme.zig");
const tokens = @import("tokens.zig");
const style = @import("style.zig");

const UiTheme = theme.UiTheme;
const StyleSheet = style.StyleSheet;
const Value = std.json.Value;

/// Format version that `save` writes and `load` accepts.
pub const format_version = 1;

/// Largest theme file that `ThemeWatcher` reads.
pub const max_file_bytes = 1 << 20;

pub const Error = error{ InvalidTheme, UnsupportedVersion, NameCollision, OutOfMemory };

/// Where and why a theme was rejected.
pub const Diagnostic = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostic) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(self: *Diagnostic, comptime format: []const u8, args: anytype) void {
        var writer: std.Io.Writer = .fixed(&self.buffer);
        // A long message is cut at the end of the buffer.
        writer.print(format, args) catch {};
        self.len = writer.end;
    }
};

/// Replaces `th` and the contents of `sheet` with the theme in `text`, and assigns `sheet` to
/// `th`. The font handle of `th` stays, since a file cannot name one. On an error both keep their
/// values and `diagnostic` says what is wrong.
pub fn load(allocator: std.mem.Allocator, text: []const u8, th: *UiTheme, sheet: *StyleSheet, diagnostic: ?*Diagnostic) Error!void {
    var ignored: Diagnostic = .{};
    const diag = diagnostic orelse &ignored;
    diag.len = 0;

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var scanner: std.json.Scanner = .initCompleteInput(arena.allocator(), text);
    var position: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&position);
    const root = std.json.parseFromTokenSourceLeaky(Value, arena.allocator(), &scanner, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        diag.set("line {d}, column {d}: not valid JSON ({s})", .{ position.getLine(), position.getColumn(), @errorName(err) });
        return error.InvalidTheme;
    };

    var fresh: StyleSheet = .init(sheet.allocator);
    defer fresh.deinit();
    var reader: Reader = .{ .diag = diag, .sheet = &fresh, .th = .initDark() };
    try reader.document(root);

    if (th.font.handle != null and reader.th.font.id == 0) reader.th.font = th.font;
    sheet.swapContents(&fresh);
    th.* = reader.th;
    th.sheet = sheet;
}

const Reader = struct {
    diag: *Diagnostic,
    sheet: *StyleSheet,
    th: UiTheme,

    fn fail(self: *Reader, comptime format: []const u8, args: anytype) Error {
        self.diag.set(format, args);
        return error.InvalidTheme;
    }

    fn object(self: *Reader, value: Value, where: []const u8) Error!std.json.ObjectMap {
        return if (value == .object) value.object else self.fail("{s}: expected an object", .{where});
    }

    fn name(self: *Reader, comptime E: type, text: []const u8, where: []const u8) Error!E {
        return std.meta.stringToEnum(E, text) orelse self.fail("{s}: unknown name \"{s}\"", .{ where, text });
    }

    fn document(self: *Reader, value: Value) Error!void {
        const root = try self.object(value, "theme");
        const Section = enum { version, base, accent, custom, semantic, levels, tokens, metrics, font, styles, classes };
        for (root.keys()) |key| _ = try self.name(Section, key, "theme");

        const version = root.get("version") orelse return self.fail("theme: \"version\" is missing", .{});
        if (version != .integer) return self.fail("version: expected an integer", .{});
        if (version.integer != format_version) {
            self.diag.set("version: {d} is not supported, expected {d}", .{ version.integer, format_version });
            return error.UnsupportedVersion;
        }
        if (root.get("base")) |base| {
            const text = if (base == .string) base.string else "";
            self.th = switch (try self.name(enum { dark, light }, text, "base")) {
                .dark => .initDark(),
                .light => .initLight(),
            };
        }
        // Later sections may name custom colours, whatever the order in the file.
        if (root.get("custom")) |section| {
            const map = try self.object(section, "custom");
            for (map.keys(), map.values()) |key, entry| {
                if (key.len == 0) return self.fail("custom: a name is empty", .{});
                self.sheet.defineToken(key, try self.color(entry, key)) catch |err| return self.sheetError(err);
            }
        }
        if (root.get("accent")) |accent| self.th.setAccent(try self.color(accent, "accent"));
        if (root.get("semantic")) |section| {
            const map = try self.object(section, "semantic");
            for (map.keys(), map.values()) |key, entry| {
                self.th.setSemantic(try self.name(tokens.SemanticToken, key, "semantic"), try self.color(entry, key));
            }
        }
        if (root.get("levels")) |section| {
            const levels = try self.object(section, "levels");
            for (levels.keys(), levels.values()) |level_name, level_value| {
                const level = try self.name(theme.SurfaceLevel, level_name, "levels");
                const map = try self.object(level_value, level_name);
                for (map.keys(), map.values()) |key, entry| {
                    self.th.setSemanticAt(try self.name(tokens.SemanticToken, key, level_name), level, try self.color(entry, key));
                }
            }
        }
        if (root.get("tokens")) |section| {
            const map = try self.object(section, "tokens");
            for (map.keys(), map.values()) |key, entry| {
                const token = try self.name(tokens.ThemeToken, key, "tokens");
                switch (try self.paint(entry, key)) {
                    .semantic => |to| self.th.mapToken(token, to),
                    .token => return self.fail("{s}: a token cannot name another token", .{key}),
                    .color => |c| self.th.setToken(token, c),
                    .custom => |hash| self.th.setToken(token, self.sheet.token(hash).?),
                }
            }
        }
        if (root.get("metrics")) |section| {
            const map = try self.object(section, "metrics");
            for (map.keys(), map.values()) |key, entry| {
                switch (try self.name(theme.MetricId, key, "metrics")) {
                    inline else => |id| @field(self.th.metrics, @tagName(id)) = try self.number(entry, key),
                }
            }
        }
        if (root.get("font")) |font| self.th.font = try self.fontId(font, "font");
        if (root.get("styles")) |section| try self.rules(section, null);
        if (root.get("classes")) |section| {
            const map = try self.object(section, "classes");
            for (map.keys(), map.values()) |key, entry| {
                if (key.len == 0) return self.fail("classes: a name is empty", .{});
                try self.rules(entry, key);
            }
        }
    }

    fn rules(self: *Reader, value: Value, class: ?[]const u8) Error!void {
        const map = try self.object(value, class orelse "styles");
        for (map.keys(), map.values()) |key, entry| {
            const part = try self.name(style.Part, key, class orelse "styles");
            if (part == .none) return self.fail("{s}: \"none\" cannot be styled", .{class orelse "styles"});
            const rule = try self.partStyle(entry, key);
            const result = if (class) |text| self.sheet.setClass(text, part, rule) else self.sheet.set(part, rule);
            result catch |err| return self.sheetError(err);
        }
    }

    fn sheetError(self: *Reader, err: anytype) Error {
        return switch (@as(anyerror, err)) {
            error.OutOfMemory => error.OutOfMemory,
            error.NameCollision => blk: {
                self.diag.set("two names have the same hash; rename one of them", .{});
                break :blk error.NameCollision;
            },
            else => self.fail("a name is empty", .{}),
        };
    }

    fn partStyle(self: *Reader, value: Value, where: []const u8) Error!style.PartStyle {
        const map = try self.object(value, where);
        var out: style.PartStyle = .{};
        for (map.keys(), map.values()) |key, entry| {
            if (std.meta.stringToEnum(std.meta.FieldEnum(style.PartStyle), key)) |state| {
                const fields = try self.object(entry, key);
                switch (state) {
                    inline else => |tag| for (fields.keys(), fields.values()) |field, item| {
                        try self.patchField(&@field(out, @tagName(tag)), field, item, where);
                    },
                }
            } else try self.patchField(&out.normal, key, entry, where);
        }
        return out;
    }

    fn patchField(self: *Reader, patch: *style.Patch, field: []const u8, value: Value, where: []const u8) Error!void {
        switch (try self.name(std.meta.FieldEnum(style.Patch), field, where)) {
            inline else => |tag| {
                const slot = &@field(patch, @tagName(tag));
                slot.* = switch (@typeInfo(@TypeOf(slot.*)).optional.child) {
                    style.Paint => try self.paint(value, field),
                    f32 => if (tag == .opacity) @min(1, try self.number(value, field)) else try self.number(value, field),
                    [4]f32 => try self.four(value, field),
                    ui_core.Edges => blk: {
                        if (value != .array) break :blk .all(try self.number(value, field));
                        const sides = try self.four(value, field);
                        break :blk .{ .top = sides[0], .right = sides[1], .bottom = sides[2], .left = sides[3] };
                    },
                    ui_core.SizeSpec => try self.size(value, field),
                    style.Font => try self.fontId(value, field),
                    ui_core.ShadowSpec => try self.shadow(value, field),
                    else => |T| @compileError("no file format for " ++ @typeName(T)),
                };
            },
        }
    }

    fn signed(self: *Reader, value: Value, where: []const u8) Error!f32 {
        const wide: f64 = switch (value) {
            .integer => |v| @floatFromInt(v),
            .float => |v| v,
            else => return self.fail("{s}: expected a number", .{where}),
        };
        if (!(@abs(wide) <= 1e6)) return self.fail("{s}: the number is too large", .{where});
        return @floatCast(wide);
    }

    fn number(self: *Reader, value: Value, where: []const u8) Error!f32 {
        const out = try self.signed(value, where);
        return if (out >= 0) out else self.fail("{s}: the number is negative", .{where});
    }

    fn four(self: *Reader, value: Value, where: []const u8) Error![4]f32 {
        if (value != .array or value.array.items.len != 4) return self.fail("{s}: expected four numbers", .{where});
        var out: [4]f32 = undefined;
        for (&out, value.array.items) |*to, item| to.* = try self.number(item, where);
        return out;
    }

    fn fontId(self: *Reader, value: Value, where: []const u8) Error!style.Font {
        if (value != .integer or value.integer < 0) return self.fail("{s}: expected a font id", .{where});
        return .{ .id = @intCast(value.integer) };
    }

    fn size(self: *Reader, value: Value, where: []const u8) Error!ui_core.SizeSpec {
        switch (value) {
            .integer, .float => return .{ .px = try self.number(value, where) },
            .string => |text| {
                if (std.mem.eql(u8, text, "auto")) return .auto;
                if (std.mem.eql(u8, text, "grow")) return .{ .grow = 1 };
                // "rem" is tried first because it also ends in "em".
                inline for (.{ .{ "%", "percent" }, .{ "rem", "rem" }, .{ "em", "em" } }) |unit| {
                    if (std.mem.endsWith(u8, text, unit[0])) {
                        const amount = std.fmt.parseFloat(f32, text[0 .. text.len - unit[0].len]) catch -1;
                        if (amount >= 0 and amount <= 1e6) return @unionInit(ui_core.SizeSpec, unit[1], amount);
                        break;
                    }
                }
            },
            .object => |map| if (map.count() == 1) {
                if (map.get("grow")) |amount| return .{ .grow = try self.number(amount, where) };
            },
            else => {},
        }
        return self.fail("{s}: expected pixels, \"50%\", \"2em\", \"1.5rem\", \"auto\", \"grow\" or {{\"grow\": n}}", .{where});
    }

    fn shadow(self: *Reader, value: Value, where: []const u8) Error!ui_core.ShadowSpec {
        const map = try self.object(value, where);
        var out: ui_core.ShadowSpec = .{};
        for (map.keys(), map.values()) |key, entry| {
            switch (try self.name(std.meta.FieldEnum(ui_core.ShadowSpec), key, where)) {
                .color => out.color = try self.color(entry, key),
                .spread => out.spread = try self.number(entry, key),
                inline .offset_x, .offset_y => |tag| @field(out, @tagName(tag)) = try self.signed(entry, key),
            }
        }
        return out;
    }

    fn color(self: *Reader, value: Value, where: []const u8) Error!graphics.Color {
        return switch (try self.paint(value, where)) {
            .color => |c| c,
            .custom => |hash| self.sheet.token(hash).?,
            else => self.fail("{s}: expected a colour or a $name", .{where}),
        };
    }

    fn paint(self: *Reader, value: Value, where: []const u8) Error!style.Paint {
        switch (value) {
            .array => |list| {
                if (list.items.len != 3 and list.items.len != 4) return self.fail("{s}: expected three or four components", .{where});
                var parts: [4]f32 = .{ 0, 0, 0, 1 };
                for (list.items, 0..) |item, i| parts[i] = try self.number(item, where);
                return .{ .color = .{ .r = parts[0], .g = parts[1], .b = parts[2], .a = parts[3] } };
            },
            .string => |text| {
                if (std.mem.startsWith(u8, text, "$")) {
                    const hash = style.nameHash(text[1..]);
                    const known = self.sheet.nameOf(hash) orelse "";
                    if (text.len == 1 or !std.mem.eql(u8, known, text[1..]) or self.sheet.token(hash) == null) {
                        return self.fail("{s}: \"{s}\" is not in \"custom\"", .{ where, text });
                    }
                    return .{ .custom = hash };
                }
                if (std.mem.cutPrefix(u8, text, "token.")) |rest| return .{ .token = try self.name(tokens.ThemeToken, rest, where) };
                if (std.mem.cutPrefix(u8, text, "semantic.")) |rest| return .{ .semantic = try self.name(tokens.SemanticToken, rest, where) };
                return .{ .color = style.parseHex(text) catch return self.fail("{s}: \"{s}\" is not a colour", .{ where, text }) };
            },
            else => return self.fail("{s}: expected a colour", .{where}),
        }
    }
};

/// Writes `th` and its style sheet so that `load` gives the same theme back. Only what differs from
/// the built-in dark or light theme is written. Font handles have no file form and are left out.
pub fn save(th: *const UiTheme, out: *std.Io.Writer) std.Io.Writer.Error!void {
    const light = th.isLight();
    const base: UiTheme = if (light) .initLight() else .initDark();
    var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("version");
    try json.write(format_version);
    try json.objectField("base");
    try json.write(if (light) "light" else "dark");

    if (th.sheet) |sheet| {
        if (sheet.custom.count() > 0) {
            try json.objectField("custom");
            try json.beginObject();
            for (sheet.custom.keys(), sheet.custom.values()) |hash, value| {
                try json.objectField(sheet.nameOf(hash).?);
                try writeColor(&json, value);
            }
            try json.endObject();
        }
    }

    try json.objectField("semantic");
    try json.beginObject();
    for (std.enums.values(tokens.SemanticToken)) |token| {
        if (!semanticChanged(th, &base, token)) continue;
        try json.objectField(@tagName(token));
        try writeColor(&json, th.props.semantic_base[@backingInt(token)]);
    }
    try json.endObject();

    try json.objectField("levels");
    try json.beginObject();
    for (std.enums.values(theme.SurfaceLevel)) |level| {
        try json.objectField(@tagName(level));
        try json.beginObject();
        for (std.enums.values(tokens.SemanticToken)) |token| {
            const value = th.props.semantic_overrides[@backingInt(level)][@backingInt(token)] orelse continue;
            // A "semantic" entry drops the levels of the base, so all of them follow it.
            const same = std.meta.eql(base.props.semantic_overrides[@backingInt(level)][@backingInt(token)], value);
            if (same and !semanticChanged(th, &base, token)) continue;
            try json.objectField(@tagName(token));
            try writeColor(&json, value);
        }
        try json.endObject();
    }
    try json.endObject();

    try json.objectField("tokens");
    try json.beginObject();
    for (std.enums.values(tokens.ThemeToken)) |token| {
        const i = @backingInt(token);
        if (th.props.token_overrides[i]) |value| {
            try json.objectField(@tagName(token));
            try writeColor(&json, value);
        } else if (th.props.token_map[i] != base.props.token_map[i]) {
            try json.objectField(@tagName(token));
            try json.print("\"semantic.{s}\"", .{@tagName(th.props.token_map[i])});
        }
    }
    try json.endObject();

    try json.objectField("metrics");
    try json.beginObject();
    inline for (comptime std.meta.fieldNames(theme.Metrics)) |name| {
        if (@field(th.metrics, name) != @field(base.metrics, name)) {
            try json.objectField(name);
            try json.write(@field(th.metrics, name));
        }
    }
    try json.endObject();
    if (th.font.id != 0) {
        try json.objectField("font");
        try json.write(th.font.id);
    }

    if (th.sheet) |sheet| try writeRules(&json, sheet);
    try json.endObject();
    try out.writeByte('\n');
}

fn semanticChanged(th: *const UiTheme, base: *const UiTheme, token: tokens.SemanticToken) bool {
    const i = @backingInt(token);
    if (!std.meta.eql(th.props.semantic_base[i], base.props.semantic_base[i])) return true;
    for (th.props.semantic_overrides, base.props.semantic_overrides) |ours, theirs| {
        if (ours[i] == null and theirs[i] != null) return true;
    }
    return false;
}

fn writeRules(json: *std.json.Stringify, sheet: *const StyleSheet) !void {
    try json.objectField("styles");
    try json.beginObject();
    for (sheet.rules.keys(), sheet.rules.values()) |key, rule| {
        if (key.class == 0) try writePart(json, sheet, key.part, rule);
    }
    try json.endObject();

    try json.objectField("classes");
    try json.beginObject();
    for (sheet.names.keys(), sheet.names.values()) |hash, name| {
        var started = false;
        for (sheet.rules.keys(), sheet.rules.values()) |key, rule| {
            if (key.class != hash) continue;
            if (!started) {
                try json.objectField(name);
                try json.beginObject();
                started = true;
            }
            try writePart(json, sheet, key.part, rule);
        }
        if (started) try json.endObject();
    }
    try json.endObject();
}

fn writePart(json: *std.json.Stringify, sheet: *const StyleSheet, part: style.Part, rule: *const style.PartStyle) !void {
    try json.objectField(@tagName(part));
    try json.beginObject();
    inline for (comptime std.meta.fieldNames(style.PartStyle)) |state| {
        const patch = &@field(rule, state);
        if (!patch.isEmpty()) {
            try json.objectField(state);
            try json.beginObject();
            inline for (comptime std.meta.fieldNames(style.Patch)) |name| {
                if (@field(patch, name)) |value| try writeField(json, sheet, name, value);
            }
            try json.endObject();
        }
    }
    try json.endObject();
}

fn writeField(json: *std.json.Stringify, sheet: *const StyleSheet, comptime name: []const u8, value: anytype) !void {
    if (@TypeOf(value) == style.Font and value.id == 0) return;
    try json.objectField(name);
    switch (@TypeOf(value)) {
        style.Paint => switch (value) {
            .color => |c| try writeColor(json, c),
            .token => |t| try json.print("\"token.{s}\"", .{@tagName(t)}),
            .semantic => |t| try json.print("\"semantic.{s}\"", .{@tagName(t)}),
            .custom => |hash| if (sheet.nameOf(hash)) |known| {
                var buffer: [512]u8 = undefined;
                try json.write(std.fmt.bufPrint(&buffer, "${s}", .{known}) catch known);
            } else try writeColor(json, theme.missing_color),
        },
        ui_core.Edges => try json.write([4]f32{ value.top, value.right, value.bottom, value.left }),
        ui_core.SizeSpec => switch (value) {
            .auto => try json.write("auto"),
            .px => |v| try json.write(v),
            .percent => |v| try json.print("\"{d}%\"", .{v}),
            .grow => |v| try json.write(.{ .grow = v }),
            inline .em, .rem => |v, unit| try json.print("\"{d}{s}\"", .{ v, @tagName(unit) }),
        },
        style.Font => try json.write(value.id),
        ui_core.ShadowSpec => {
            try json.beginObject();
            inline for (.{ "offset_x", "offset_y", "spread" }) |field| {
                try json.objectField(field);
                try json.write(@field(value, field));
            }
            try json.objectField("color");
            try writeColor(json, value.color);
            try json.endObject();
        },
        else => try json.write(value),
    }
}

/// Uses the short form when it is exact.
fn writeColor(json: *std.json.Stringify, value: graphics.Color) !void {
    var bytes: [4]u8 = undefined;
    var exact = true;
    for (&bytes, [4]f32{ value.r, value.g, value.b, value.a }) |*byte, part| {
        byte.* = @intFromFloat(@round(std.math.clamp(part, 0, 1) * 255));
        if (@as(f32, @floatFromInt(byte.*)) / 255.0 != part) exact = false;
    }
    if (!exact) return json.write([4]f32{ value.r, value.g, value.b, value.a });
    if (bytes[3] == 255) return json.print("\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ bytes[0], bytes[1], bytes[2] });
    return json.print("\"#{x:0>2}{x:0>2}{x:0>2}{x:0>2}\"", .{ bytes[0], bytes[1], bytes[2], bytes[3] });
}

/// Writes `th` to `path`. The file is replaced in one step, so a watcher never reads half of it.
pub fn saveFile(io: std.Io, allocator: std.mem.Allocator, th: *const UiTheme, path: []const u8) !void {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try save(th, &text.writer);
    const temporary = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(temporary);
    const cwd: std.Io.Dir = .cwd();
    try cwd.writeFile(io, .{ .sub_path = temporary, .data = text.written() });
    errdefer cwd.deleteFile(io, temporary) catch {};
    try cwd.rename(temporary, cwd, path, io);
}

/// Reloads a theme file when it changes. A broken file keeps the last good theme.
///
/// ```zig
/// var watcher: ThemeWatcher = .init(io, allocator, "editor.theme.json", th, &sheet);
/// _ = watcher.poll(); // Loads the file. Call it again every frame or every few hundred ms.
/// ```
pub const ThemeWatcher = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    /// Borrowed, as are `th` and `sheet`.
    path: []const u8,
    th: *UiTheme,
    sheet: *StyleSheet,
    seen: ?Stamp = null,
    diagnostic: Diagnostic = .{},

    const Stamp = struct { modified: i96, size: u64, inode: std.Io.File.INode };

    pub const Result = enum {
        unchanged,
        reloaded,
        /// The file is missing or broken; `diagnostic` says why. Reported once per change.
        failed,
    };

    pub fn init(io: std.Io, allocator: std.mem.Allocator, path: []const u8, th: *UiTheme, sheet: *StyleSheet) ThemeWatcher {
        return .{ .io = io, .allocator = allocator, .path = path, .th = th, .sheet = sheet };
    }

    /// Checks the file once and loads it if it changed since the last call.
    pub fn poll(self: *ThemeWatcher) Result {
        const cwd: std.Io.Dir = .cwd();
        const now: Stamp = if (cwd.statFile(self.io, self.path, .{})) |stat|
            .{ .modified = stat.mtime.nanoseconds, .size = stat.size, .inode = stat.inode }
        else |err| {
            // Size zero with no time marks a missing file, so that it is reported only once.
            const missing: Stamp = .{ .modified = 0, .size = 0, .inode = 0 };
            if (self.seen != null and std.meta.eql(self.seen.?, missing)) return .unchanged;
            self.seen = missing;
            self.diagnostic.set("{s}: {s}", .{ self.path, @errorName(err) });
            return .failed;
        };
        if (self.seen != null and std.meta.eql(self.seen.?, now)) return .unchanged;
        const text = cwd.readFileAlloc(self.io, self.path, self.allocator, .limited(max_file_bytes)) catch |err| {
            self.seen = now;
            self.diagnostic.set("{s}: {s}", .{ self.path, @errorName(err) });
            return .failed;
        };
        defer self.allocator.free(text);
        // The stamp is older than the text: a write in between is seen by the next poll.
        self.seen = now;
        load(self.allocator, text, self.th, self.sheet, &self.diagnostic) catch |err| {
            if (self.diagnostic.len == 0) self.diagnostic.set("{s}", .{@errorName(err)});
            return .failed;
        };
        return .reloaded;
    }
};
