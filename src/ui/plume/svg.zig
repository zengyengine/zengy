//! Monochrome icons from SVG files.
//!
//! An icon takes the colour of the widget it is on, as built-in icons do, so it follows the theme
//! and its states. Shapes are drawn on the CPU with smooth edges and reach the renderer as plain
//! rectangles, which every backend supports.
//!
//! Supported: `path`, `rect`, `circle`, `ellipse`, `line`, `polyline`, `polygon` and `g`, with
//! fills (both fill rules, holes included), strokes (caps, joins, miter limit), transforms and
//! opacity. Colours only matter as `none` or not. Text, images, `use`, gradients, masks and style
//! sheets are not supported; elements that would draw something wrong are an error.
//!
//! ```zig
//! var save: svg.Icon = try .parse(allocator, @embedFile("save.svg"));
//! defer save.deinit(); // After the nodes that show it.
//! _ = try controls.button.button(tree, mgr, th, bar, .{ .label = "", .shape = save.shape() });
//! ```

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");

pub const Error = error{
    /// The text is not well-formed, or a value cannot be read.
    InvalidSvg,
    /// The file uses an element that cannot be drawn.
    UnsupportedElement,
    /// The icon has too many points or is nested too deeply.
    TooComplex,
    OutOfMemory,
};

const max_text = 256 * 1024;
const max_points = 1 << 16;
const max_depth = 32;
/// Largest drawn resolution. Bigger icons are stretched from it.
const max_pixels = 512;
/// Scan lines per pixel row.
const sub_rows = 8;

const Point = [2]f32;
/// Points `first..first + len` form one closed contour.
const Contour = struct { first: u32, len: u32 };
const Shape = struct { first: u32, len: u32, even_odd: bool, alpha: f32 };

const Cap = enum { butt, round, square };
const Join = enum { miter, round, bevel };

/// A parsed icon. It must outlive the nodes that show it, and is used from one thread at a time.
pub const Icon = struct {
    allocator: std.mem.Allocator,
    points: []Point,
    contours: []Contour,
    shapes: []Shape,
    /// Smallest x and y, width and height of the drawing.
    view: [4]f32,
    masks: [cached_sizes]Mask = @splat(.{}),
    clock: u64 = 0,

    /// Sizes that are kept ready.
    const cached_sizes = 4;

    const Mask = struct { pixels: usize = 0, used: u64 = 0, coverage: []u8 = &.{} };

    /// Reads the text of an SVG file. The text is not needed afterwards.
    pub fn parse(allocator: std.mem.Allocator, text: []const u8) Error!Icon {
        if (text.len > max_text) return error.TooComplex;
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var parser: Parser = .{ .arena = arena.allocator(), .text = text };
        try parser.document();
        const points = try allocator.dupe(Point, parser.points.items);
        errdefer allocator.free(points);
        const contours = try allocator.dupe(Contour, parser.contours.items);
        errdefer allocator.free(contours);
        return .{
            .allocator = allocator,
            .points = points,
            .contours = contours,
            .shapes = try allocator.dupe(Shape, parser.shapes.items),
            .view = parser.view.?,
        };
    }

    pub fn deinit(self: *Icon) void {
        for (self.masks) |entry| self.allocator.free(entry.coverage);
        self.allocator.free(self.points);
        self.allocator.free(self.contours);
        self.allocator.free(self.shapes);
        self.* = undefined;
    }

    /// The icon in the form that nodes take. `self` must not move while a node shows it.
    pub fn shape(self: *Icon) ui_core.IconShape {
        return .{ .context = self, .paint = paint };
    }

    fn paint(
        context: *anyopaque,
        x: f32,
        y: f32,
        size: f32,
        color: graphics.Color,
        out: *std.ArrayList(graphics.DrawCommand),
        allocator: std.mem.Allocator,
    ) anyerror!void {
        const self: *Icon = @ptrCast(@alignCast(context));
        if (!(size >= 1) or color.a <= 0) return;
        const pixels: usize = @intFromFloat(@round(@min(size, max_pixels)));
        const cell = if (size > max_pixels) size / max_pixels else 1;
        const coverage = try self.mask(pixels);
        // Whole pixels keep the smoothed edges sharp.
        const left = @round(x);
        const top = @round(y);

        var row: usize = 0;
        while (row < pixels) {
            const line = coverage[row * pixels ..][0..pixels];
            var same: usize = 1;
            while (row + same < pixels and std.mem.eql(u8, line, coverage[(row + same) * pixels ..][0..pixels])) same += 1;
            var col: usize = 0;
            while (col < pixels) {
                const value = line[col];
                const from = col;
                while (col < pixels and line[col] == value) col += 1;
                if (value == 0) continue;
                var tint = color;
                tint.a *= @as(f32, @floatFromInt(value)) / 255.0;
                try out.append(allocator, .{ .rect = .{
                    .x = left + @as(f32, @floatFromInt(from)) * cell,
                    .y = top + @as(f32, @floatFromInt(row)) * cell,
                    .width = @as(f32, @floatFromInt(col - from)) * cell,
                    .height = @as(f32, @floatFromInt(same)) * cell,
                    .color = tint,
                } });
            }
            row += same;
        }
    }

    /// Coverage of a square of `pixels` per side, from 0 to 255, row by row.
    fn mask(self: *Icon, pixels: usize) error{OutOfMemory}![]const u8 {
        self.clock += 1;
        var oldest = &self.masks[0];
        for (&self.masks) |*entry| {
            if (entry.pixels == pixels) {
                entry.used = self.clock;
                return entry.coverage;
            }
            if (entry.used < oldest.used) oldest = entry;
        }
        const coverage = try self.allocator.alloc(u8, pixels * pixels);
        errdefer self.allocator.free(coverage);
        try self.rasterize(pixels, coverage);
        self.allocator.free(oldest.coverage);
        oldest.* = .{ .pixels = pixels, .used = self.clock, .coverage = coverage };
        return coverage;
    }

    fn rasterize(self: *const Icon, pixels: usize, out: []u8) error{OutOfMemory}!void {
        const n: f32 = @floatFromInt(pixels);
        const scale = n / @max(self.view[2], self.view[3]);
        // A drawing that is not square sits in the middle.
        const dx = (n - self.view[2] * scale) * 0.5 - self.view[0] * scale;
        const dy = (n - self.view[3] * scale) * 0.5 - self.view[1] * scale;

        const total = try self.allocator.alloc(f32, pixels);
        defer self.allocator.free(total);
        const layer = try self.allocator.alloc(f32, pixels);
        defer self.allocator.free(layer);
        var crossings: std.ArrayList(Crossing) = .empty;
        defer crossings.deinit(self.allocator);

        for (0..pixels) |row| {
            @memset(total, 0);
            for (self.shapes) |item| {
                @memset(layer, 0);
                for (0..sub_rows) |sub| {
                    const y = @as(f32, @floatFromInt(row)) + (@as(f32, @floatFromInt(sub)) + 0.5) / sub_rows;
                    crossings.clearRetainingCapacity();
                    for (self.contours[item.first..][0..item.len]) |contour| {
                        const ring = self.points[contour.first..][0..contour.len];
                        var a = ring[ring.len - 1];
                        for (ring) |b| {
                            defer a = b;
                            const ay = a[1] * scale + dy;
                            const by = b[1] * scale + dy;
                            if ((ay <= y) == (by <= y)) continue;
                            const ax = a[0] * scale + dx;
                            const bx = b[0] * scale + dx;
                            try crossings.append(self.allocator, .{
                                .x = ax + (y - ay) / (by - ay) * (bx - ax),
                                .turn = if (by > ay) 1 else -1,
                            });
                        }
                    }
                    std.mem.sort(Crossing, crossings.items, {}, Crossing.before);
                    var winding: i32 = 0;
                    for (crossings.items, 0..) |crossing, i| {
                        winding += crossing.turn;
                        const inside = if (item.even_odd) i % 2 == 0 else winding != 0;
                        if (inside and i + 1 < crossings.items.len) addSpan(layer, crossing.x, crossings.items[i + 1].x);
                    }
                }
                for (total, layer) |*sum, cover| {
                    const c = @min(1, cover / sub_rows) * item.alpha;
                    sum.* = 1 - (1 - sum.*) * (1 - c);
                }
            }
            for (out[row * pixels ..][0..pixels], total) |*to, cover| to.* = @intFromFloat(@round(cover * 255));
        }
    }

    const Crossing = struct {
        x: f32,
        turn: i32,

        fn before(_: void, a: Crossing, b: Crossing) bool {
            return a.x < b.x;
        }
    };

    /// Adds how much of each pixel lies between `from` and `to`.
    fn addSpan(line: []f32, from: f32, to: f32) void {
        const end: f32 = @floatFromInt(line.len);
        const a = std.math.clamp(from, 0, end);
        const b = std.math.clamp(to, 0, end);
        if (b <= a) return;
        const first: usize = @intFromFloat(@floor(a));
        const last: usize = @min(line.len - 1, @as(usize, @intFromFloat(@floor(b))));
        if (first >= last) {
            line[last] += b - a;
            return;
        }
        line[first] += @as(f32, @floatFromInt(first + 1)) - a;
        for (line[first + 1 .. last]) |*cell| cell.* += 1;
        line[last] += b - @as(f32, @floatFromInt(last));
    }
};

/// `x' = m[0] x + m[2] y + m[4]`, `y' = m[1] x + m[3] y + m[5]`.
const Matrix = [6]f32;

fn multiply(m: Matrix, n: Matrix) Matrix {
    return .{
        m[0] * n[0] + m[2] * n[1],        m[1] * n[0] + m[3] * n[1],
        m[0] * n[2] + m[2] * n[3],        m[1] * n[2] + m[3] * n[3],
        m[0] * n[4] + m[2] * n[5] + m[4], m[1] * n[4] + m[3] * n[5] + m[5],
    };
}

/// Presentation values that children inherit.
const State = struct {
    matrix: Matrix = .{ 1, 0, 0, 1, 0, 0 },
    fill: bool = true,
    stroke: bool = false,
    width: f32 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f32 = 4,
    even_odd: bool = false,
    opacity: f32 = 1,
    fill_opacity: f32 = 1,
    stroke_opacity: f32 = 1,
};

const Attribute = struct { name: []const u8, value: []const u8 };

const Parser = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    at: usize = 0,
    view: ?[4]f32 = null,
    points: std.ArrayList(Point) = .empty,
    contours: std.ArrayList(Contour) = .empty,
    shapes: std.ArrayList(Shape) = .empty,
    /// Points of the element being read, before its transform.
    outline: std.ArrayList(Point) = .empty,
    parts: std.ArrayList(Part) = .empty,

    /// A subpath of `outline`.
    const Part = struct { first: usize, len: usize = 0, closed: bool = false };

    const Element = enum {
        svg,
        g,
        path,
        rect,
        circle,
        ellipse,
        line,
        polyline,
        polygon,
        defs,
        title,
        desc,
        metadata,
        clipPath,

        fn hidden(self: Element) bool {
            return switch (self) {
                .defs, .title, .desc, .metadata, .clipPath => true,
                else => false,
            };
        }
    };

    fn document(self: *Parser) Error!void {
        var states: [max_depth]State = undefined;
        var names: [max_depth][]const u8 = undefined;
        var depth: usize = 0;
        // Depth of the outermost element whose content is not drawn.
        var hidden_at: ?usize = null;
        var attributes: std.ArrayList(Attribute) = .empty;

        while (std.mem.findScalarPos(u8, self.text, self.at, '<')) |open| {
            self.at = open + 1;
            const rest = self.text[self.at..];
            if (std.mem.startsWith(u8, rest, "!--")) {
                try self.skipPast("-->");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "?")) {
                try self.skipPast("?>");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "!")) {
                try self.skipPast(">");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "/")) {
                self.at += 1;
                const name = self.word();
                if (depth == 0 or !std.mem.eql(u8, names[depth - 1], name)) return error.InvalidSvg;
                try self.skipPast(">");
                depth -= 1;
                if (hidden_at == depth) hidden_at = null;
                if (depth == 0) break;
                continue;
            }

            const name = self.word();
            if (name.len == 0) return error.InvalidSvg;
            attributes.clearRetainingCapacity();
            const closed = try self.readAttributes(&attributes);
            if (hidden_at == null) {
                // Names with a prefix belong to editors, not to the drawing.
                const foreign = std.mem.findScalar(u8, name, ':') != null;
                const element = std.meta.stringToEnum(Element, name) orelse
                    if (foreign) Element.metadata else return error.UnsupportedElement;
                if (depth == 0 and element != .svg) return error.InvalidSvg;
                if (depth >= max_depth) return error.TooComplex;
                if (element.hidden()) {
                    if (!closed) hidden_at = depth;
                } else {
                    var state: State = if (depth == 0) .{} else states[depth - 1];
                    try readState(&state, attributes.items);
                    states[depth] = state;
                    if (element == .svg) {
                        if (depth > 0) return error.UnsupportedElement;
                        try self.readView(attributes.items);
                    } else try self.draw(element, state, attributes.items);
                }
            }
            if (closed) continue;
            if (depth >= max_depth) return error.TooComplex;
            names[depth] = name;
            depth += 1;
        }
        if (depth != 0 or self.view == null) return error.InvalidSvg;
    }

    fn skipPast(self: *Parser, end: []const u8) Error!void {
        const found = std.mem.findPos(u8, self.text, self.at, end) orelse return error.InvalidSvg;
        self.at = found + end.len;
    }

    fn skipSpace(self: *Parser) void {
        while (self.at < self.text.len and std.ascii.isWhitespace(self.text[self.at])) self.at += 1;
    }

    fn word(self: *Parser) []const u8 {
        const from = self.at;
        while (self.at < self.text.len) : (self.at += 1) {
            switch (self.text[self.at]) {
                'a'...'z', 'A'...'Z', '0'...'9', '-', '_', ':', '.' => {},
                else => break,
            }
        }
        return self.text[from..self.at];
    }

    /// Reads up to the end of a tag. Returns true for `/>`.
    fn readAttributes(self: *Parser, out: *std.ArrayList(Attribute)) Error!bool {
        while (true) {
            self.skipSpace();
            if (self.at >= self.text.len) return error.InvalidSvg;
            if (self.text[self.at] == '>') {
                self.at += 1;
                return false;
            }
            if (std.mem.startsWith(u8, self.text[self.at..], "/>")) {
                self.at += 2;
                return true;
            }
            const name = self.word();
            self.skipSpace();
            if (name.len == 0 or self.at >= self.text.len or self.text[self.at] != '=') return error.InvalidSvg;
            self.at += 1;
            self.skipSpace();
            if (self.at >= self.text.len) return error.InvalidSvg;
            const quote = self.text[self.at];
            if (quote != '"' and quote != '\'') return error.InvalidSvg;
            self.at += 1;
            const end = std.mem.findScalarPos(u8, self.text, self.at, quote) orelse return error.InvalidSvg;
            try out.append(self.arena, .{ .name = name, .value = self.text[self.at..end] });
            self.at = end + 1;
        }
    }

    fn readView(self: *Parser, attributes: []const Attribute) Error!void {
        var view: [4]f32 = .{ 0, 0, 0, 0 };
        if (find(attributes, "viewBox")) |text| {
            var numbers: Numbers = .{ .text = text };
            for (&view) |*value| value.* = (try numbers.next()) orelse return error.InvalidSvg;
        } else {
            view[2] = try length(attributes, "width", 0);
            view[3] = try length(attributes, "height", 0);
        }
        if (!(view[2] > 0 and view[3] > 0)) return error.InvalidSvg;
        self.view = view;
    }

    fn readState(state: *State, attributes: []const Attribute) Error!void {
        // `opacity` applies to the group; the others are inherited and replaced.
        for (attributes) |attribute| try applyProperty(state, attribute.name, attribute.value);
        const css = find(attributes, "style") orelse return;
        var declarations = std.mem.splitScalar(u8, css, ';');
        while (declarations.next()) |declaration| {
            const colon = std.mem.findScalar(u8, declaration, ':') orelse continue;
            const space = " \t\r\n";
            try applyProperty(state, std.mem.trim(u8, declaration[0..colon], space), std.mem.trim(u8, declaration[colon + 1 ..], space));
        }
    }

    fn applyProperty(state: *State, name: []const u8, value: []const u8) Error!void {
        const Property = enum {
            fill,
            stroke,
            @"stroke-width",
            @"stroke-linecap",
            @"stroke-linejoin",
            @"stroke-miterlimit",
            @"fill-rule",
            opacity,
            @"fill-opacity",
            @"stroke-opacity",
            transform,
        };
        const property = std.meta.stringToEnum(Property, name) orelse return;
        if (std.mem.eql(u8, value, "inherit")) return;
        switch (property) {
            .fill => state.fill = visible(value),
            .stroke => state.stroke = visible(value),
            .@"stroke-width" => state.width = @max(0, try parseLength(value)),
            .@"stroke-linecap" => state.cap = std.meta.stringToEnum(Cap, value) orelse return error.InvalidSvg,
            .@"stroke-linejoin" => state.join = std.meta.stringToEnum(Join, value) orelse .miter,
            .@"stroke-miterlimit" => state.miter_limit = @max(1, try parseLength(value)),
            .@"fill-rule" => state.even_odd = std.mem.eql(u8, value, "evenodd"),
            .opacity => state.opacity *= try fraction(value),
            .@"fill-opacity" => state.fill_opacity = try fraction(value),
            .@"stroke-opacity" => state.stroke_opacity = try fraction(value),
            .transform => state.matrix = multiply(state.matrix, try parseTransform(value)),
        }
    }

    fn visible(paint: []const u8) bool {
        return !std.mem.eql(u8, paint, "none") and !std.mem.eql(u8, paint, "transparent");
    }

    fn fraction(text: []const u8) Error!f32 {
        const percent = std.mem.endsWith(u8, text, "%");
        const value = try parseLength(if (percent) text[0 .. text.len - 1] else text);
        return std.math.clamp(if (percent) value / 100 else value, 0, 1);
    }

    fn draw(self: *Parser, element: Element, state: State, a: []const Attribute) Error!void {
        self.outline.clearRetainingCapacity();
        self.parts.clearRetainingCapacity();
        switch (element) {
            .g => return,
            .path => try self.path(find(a, "d") orelse return),
            .rect => {
                const x = try length(a, "x", 0);
                const y = try length(a, "y", 0);
                const w = try length(a, "width", 0);
                const h = try length(a, "height", 0);
                if (w <= 0 or h <= 0) return;
                const given_x: ?f32 = if (find(a, "rx")) |text| try parseLength(text) else null;
                const given_y: ?f32 = if (find(a, "ry")) |text| try parseLength(text) else null;
                const rx = std.math.clamp(given_x orelse given_y orelse 0, 0, w / 2);
                const ry = std.math.clamp(given_y orelse given_x orelse 0, 0, h / 2);
                if (rx == 0 or ry == 0) {
                    try self.moveTo(.{ x, y });
                    for ([_]Point{ .{ x + w, y }, .{ x + w, y + h }, .{ x, y + h } }) |p| try self.lineTo(p);
                } else {
                    try self.moveTo(.{ x + rx, y });
                    try self.lineTo(.{ x + w - rx, y });
                    try self.ellipseArc(.{ x + w - rx, y + ry }, rx, ry, -std.math.pi / 2.0, 0);
                    try self.ellipseArc(.{ x + w - rx, y + h - ry }, rx, ry, 0, std.math.pi / 2.0);
                    try self.ellipseArc(.{ x + rx, y + h - ry }, rx, ry, std.math.pi / 2.0, std.math.pi);
                    try self.ellipseArc(.{ x + rx, y + ry }, rx, ry, std.math.pi, 1.5 * std.math.pi);
                }
                self.closePart();
            },
            .circle, .ellipse => {
                const r = try length(a, "r", 0);
                const rx = if (element == .circle) r else try length(a, "rx", 0);
                const ry = if (element == .circle) r else try length(a, "ry", 0);
                if (rx <= 0 or ry <= 0) return;
                const center: Point = .{ try length(a, "cx", 0), try length(a, "cy", 0) };
                try self.moveTo(.{ center[0] + rx, center[1] });
                try self.ellipseArc(center, rx, ry, 0, 2 * std.math.pi);
                self.closePart();
            },
            .line => {
                try self.moveTo(.{ try length(a, "x1", 0), try length(a, "y1", 0) });
                try self.lineTo(.{ try length(a, "x2", 0), try length(a, "y2", 0) });
            },
            .polyline, .polygon => {
                var numbers: Numbers = .{ .text = find(a, "points") orelse return };
                while (try numbers.next()) |x| {
                    const p: Point = .{ x, (try numbers.next()) orelse return error.InvalidSvg };
                    if (self.parts.items.len == 0) try self.moveTo(p) else try self.lineTo(p);
                }
                if (element == .polygon) self.closePart();
            },
            else => unreachable,
        }
        if (state.fill) try self.fillShape(state);
        if (state.stroke and state.width > 0) try self.strokeShape(state);
    }

    // --- Outline -------------------------------------------------------------------------------

    fn moveTo(self: *Parser, p: Point) Error!void {
        try self.parts.append(self.arena, .{ .first = self.outline.items.len });
        try self.lineTo(p);
    }

    fn lineTo(self: *Parser, p: Point) Error!void {
        if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return error.InvalidSvg;
        if (self.outline.items.len >= max_points) return error.TooComplex;
        try self.outline.append(self.arena, p);
        self.parts.items[self.parts.items.len - 1].len += 1;
    }

    fn closePart(self: *Parser) void {
        if (self.parts.items.len > 0) self.parts.items[self.parts.items.len - 1].closed = true;
    }

    /// Smallest detail of a curve that is kept.
    fn tolerance(self: *const Parser) f32 {
        const view = self.view.?;
        return @max(view[2], view[3]) / 1500;
    }

    fn cubicTo(self: *Parser, p0: Point, p1: Point, p2: Point, p3: Point) Error!void {
        const reach = distance(p0, p1) + distance(p1, p2) + distance(p2, p3);
        const wanted = @ceil(@sqrt(reach / self.tolerance() * 0.75));
        // Also covers a reach that is not finite; `lineTo` then rejects the points.
        const steps: usize = if (wanted >= 1 and wanted <= 64) @intFromFloat(wanted) else 64;
        for (1..steps + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const u = 1 - t;
            var p: Point = undefined;
            for (&p, p0, p1, p2, p3) |*out, a, b, c, d| {
                out.* = u * u * u * a + 3 * u * u * t * b + 3 * u * t * t * c + t * t * t * d;
            }
            try self.lineTo(p);
        }
    }

    fn ellipseArc(self: *Parser, center: Point, rx: f32, ry: f32, from: f32, to: f32) Error!void {
        const steps = self.arcSteps(@max(rx, ry), to - from);
        for (0..steps + 1) |i| {
            const angle = from + (to - from) * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            try self.lineTo(.{ center[0] + rx * @cos(angle), center[1] + ry * @sin(angle) });
        }
    }

    fn arcSteps(self: *const Parser, radius: f32, sweep: f32) usize {
        const step = 2 * std.math.acos(std.math.clamp(1 - self.tolerance() / @max(radius, 1e-6), 0, 0.999));
        const wanted = @ceil(@abs(sweep) / step);
        return if (wanted >= 1 and wanted <= 128) @intFromFloat(wanted) else if (wanted < 1) 1 else 128;
    }

    /// The arc of a path command, given by its end points.
    fn arcTo(self: *Parser, from: Point, rx_in: f32, ry_in: f32, degrees: f32, large: bool, sweep: bool, to: Point) Error!void {
        var rx = @abs(rx_in);
        var ry = @abs(ry_in);
        if (std.meta.eql(from, to)) return;
        if (rx == 0 or ry == 0) return self.lineTo(to);
        const phi = std.math.degreesToRadians(degrees);
        const c = @cos(phi);
        const s = @sin(phi);
        const hx = (from[0] - to[0]) / 2;
        const hy = (from[1] - to[1]) / 2;
        const x = c * hx + s * hy;
        const y = -s * hx + c * hy;
        const excess = (x * x) / (rx * rx) + (y * y) / (ry * ry);
        if (excess > 1) {
            rx *= @sqrt(excess);
            ry *= @sqrt(excess);
        }
        const top = rx * rx * ry * ry - rx * rx * y * y - ry * ry * x * x;
        const bottom = rx * rx * y * y + ry * ry * x * x;
        var k = if (bottom > 0) @sqrt(@max(0, top / bottom)) else 0;
        if (large == sweep) k = -k;
        const cx = k * rx * y / ry;
        const cy = -k * ry * x / rx;
        const center: Point = .{ c * cx - s * cy + (from[0] + to[0]) / 2, s * cx + c * cy + (from[1] + to[1]) / 2 };
        const start = std.math.atan2((y - cy) / ry, (x - cx) / rx);
        const end = std.math.atan2((-y - cy) / ry, (-x - cx) / rx);
        var turn = end - start;
        if (sweep and turn < 0) turn += 2 * std.math.pi;
        if (!sweep and turn > 0) turn -= 2 * std.math.pi;
        const steps = self.arcSteps(@max(rx, ry), turn);
        for (1..steps) |i| {
            const angle = start + turn * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const ex = rx * @cos(angle);
            const ey = ry * @sin(angle);
            try self.lineTo(.{ center[0] + c * ex - s * ey, center[1] + s * ex + c * ey });
        }
        try self.lineTo(to);
    }

    fn path(self: *Parser, text: []const u8) Error!void {
        var in: Numbers = .{ .text = text };
        var command: u8 = 0;
        var pen: Point = .{ 0, 0 };
        var start: Point = .{ 0, 0 };
        // Control point that `S` and `T` mirror, and the kind of curve it came from.
        var control: Point = .{ 0, 0 };
        var previous: u8 = 0;
        // `Z` ends a subpath; drawing on starts a new one at the same place.
        var open = false;
        while (true) {
            if (in.command()) |found| {
                command = found;
            } else if (in.atEnd()) {
                return;
            } else if (command == 0 or command == 'Z' or command == 'z') {
                return error.InvalidSvg;
            }
            const relative = std.ascii.isLower(command);
            const kind = std.ascii.toUpper(command);
            if (previous == 0 and kind != 'M') return error.InvalidSvg;
            const base: Point = if (relative) pen else .{ 0, 0 };
            if (kind != 'M' and kind != 'Z' and !open) {
                try self.moveTo(pen);
                open = true;
            }
            switch (kind) {
                'M' => {
                    pen = try in.point(base);
                    start = pen;
                    try self.moveTo(pen);
                    open = true;
                    // More pairs after a move are lines.
                    command = if (relative) 'l' else 'L';
                },
                'L' => {
                    pen = try in.point(base);
                    try self.lineTo(pen);
                },
                'H' => {
                    pen[0] = base[0] + try in.need();
                    try self.lineTo(pen);
                },
                'V' => {
                    pen[1] = base[1] + try in.need();
                    try self.lineTo(pen);
                },
                'C', 'S' => {
                    const first = if (kind == 'C') try in.point(base) else if (previous == 'C') mirror(control, pen) else pen;
                    control = try in.point(base);
                    const end = try in.point(base);
                    try self.cubicTo(pen, first, control, end);
                    pen = end;
                },
                'Q', 'T' => {
                    control = if (kind == 'Q') try in.point(base) else if (previous == 'Q') mirror(control, pen) else pen;
                    const end = try in.point(base);
                    try self.cubicTo(pen, blend(pen, control), blend(end, control), end);
                    pen = end;
                },
                'A' => {
                    const rx = try in.need();
                    const ry = try in.need();
                    const angle = try in.need();
                    const large = try in.flag();
                    const sweep = try in.flag();
                    const end = try in.point(base);
                    try self.arcTo(pen, rx, ry, angle, large, sweep, end);
                    pen = end;
                },
                'Z' => {
                    if (open) self.closePart();
                    open = false;
                    pen = start;
                },
                else => return error.InvalidSvg,
            }
            previous = switch (kind) {
                'C', 'S' => 'C',
                'Q', 'T' => 'Q',
                else => kind,
            };
        }
    }

    // --- Shapes --------------------------------------------------------------------------------

    fn fillShape(self: *Parser, state: State) Error!void {
        const first = self.contours.items.len;
        for (self.parts.items) |part| {
            if (part.len >= 3) try self.contour(state.matrix, self.outline.items[part.first..][0..part.len], false);
        }
        try self.finishShape(first, state.even_odd, state.opacity * state.fill_opacity);
    }

    fn finishShape(self: *Parser, first: usize, even_odd: bool, alpha: f32) Error!void {
        const len = self.contours.items.len - first;
        if (len == 0 or alpha <= 0) return;
        try self.shapes.append(self.arena, .{ .first = @intCast(first), .len = @intCast(len), .even_odd = even_odd, .alpha = alpha });
    }

    /// Adds a closed ring. `oriented` makes all rings turn the same way, so that overlaps add up.
    fn contour(self: *Parser, m: Matrix, ring: []const Point, oriented: bool) Error!void {
        if (self.points.items.len + ring.len > max_points) return error.TooComplex;
        var area: f32 = 0;
        if (oriented) {
            var a = ring[ring.len - 1];
            for (ring) |b| {
                area += a[0] * b[1] - b[0] * a[1];
                a = b;
            }
        }
        const first = self.points.items.len;
        for (0..ring.len) |i| {
            const p = ring[if (area < 0) ring.len - 1 - i else i];
            const q: Point = .{ m[0] * p[0] + m[2] * p[1] + m[4], m[1] * p[0] + m[3] * p[1] + m[5] };
            if (!std.math.isFinite(q[0]) or !std.math.isFinite(q[1])) return error.InvalidSvg;
            try self.points.append(self.arena, q);
        }
        try self.contours.append(self.arena, .{ .first = @intCast(first), .len = @intCast(ring.len) });
    }

    /// Turns lines into one box per segment plus joins and caps. Together they are the stroke.
    fn strokeShape(self: *Parser, state: State) Error!void {
        const first = self.contours.items.len;
        const half = state.width / 2;
        for (self.parts.items) |part| {
            var line: std.ArrayList(Point) = .empty;
            for (self.outline.items[part.first..][0..part.len]) |p| {
                if (line.items.len == 0 or distance(line.items[line.items.len - 1], p) > 1e-6) try line.append(self.arena, p);
            }
            if (part.closed and line.items.len > 1 and distance(line.items[0], line.items[line.items.len - 1]) <= 1e-6) _ = line.pop();
            const pts = line.items;
            if (pts.len == 1) {
                // A line without length still shows its caps.
                const p = pts[0];
                switch (state.cap) {
                    .butt => {},
                    .round => try self.disc(state.matrix, p, half),
                    .square => try self.contour(state.matrix, &.{
                        .{ p[0] - half, p[1] - half }, .{ p[0] + half, p[1] - half },
                        .{ p[0] + half, p[1] + half }, .{ p[0] - half, p[1] + half },
                    }, true),
                }
                continue;
            }
            if (pts.len == 0) continue;
            const segments = if (part.closed) pts.len else pts.len - 1;
            for (0..segments) |i| {
                var a = pts[i];
                var b = pts[(i + 1) % pts.len];
                const d = direction(a, b);
                const starts = !part.closed and i == 0;
                const ends = !part.closed and i + 1 == segments;
                if (state.cap == .round) {
                    if (starts) try self.disc(state.matrix, a, half);
                    if (ends) try self.disc(state.matrix, b, half);
                }
                if (!ends) try self.joint(state, b, d, direction(b, pts[(i + 2) % pts.len]), half);
                if (state.cap == .square) {
                    if (starts) a = .{ a[0] - d[0] * half, a[1] - d[1] * half };
                    if (ends) b = .{ b[0] + d[0] * half, b[1] + d[1] * half };
                }
                const nx = -d[1] * half;
                const ny = d[0] * half;
                try self.contour(state.matrix, &.{
                    .{ a[0] + nx, a[1] + ny }, .{ b[0] + nx, b[1] + ny },
                    .{ b[0] - nx, b[1] - ny }, .{ a[0] - nx, a[1] - ny },
                }, true);
            }
        }
        try self.finishShape(first, false, state.opacity * state.stroke_opacity);
    }

    fn joint(self: *Parser, state: State, p: Point, in: Point, out: Point, half: f32) Error!void {
        const turn = in[0] * out[1] - in[1] * out[0];
        const along = in[0] * out[0] + in[1] * out[1];
        if (@abs(turn) < 1e-5 and along > 0) return;
        // Points of a flattened curve turn only a little and need no disc.
        if (state.join == .round and along < 0.98) return self.disc(state.matrix, p, half);
        // The gap opens on the outer side of the turn.
        const side: f32 = if (turn > 0) -half else half;
        const a: Point = .{ p[0] - in[1] * side, p[1] + in[0] * side };
        const b: Point = .{ p[0] - out[1] * side, p[1] + out[0] * side };
        // Length of the miter in units of half the width.
        const ratio = @sqrt(2 / @max(1e-9, 1 + along));
        if (state.join == .miter and ratio <= state.miter_limit) {
            const middle: Point = .{ (a[0] + b[0]) / 2 - p[0], (a[1] + b[1]) / 2 - p[1] };
            const reach = @sqrt(middle[0] * middle[0] + middle[1] * middle[1]);
            if (reach > 1e-9) {
                const stretch = ratio * half / reach;
                return self.contour(state.matrix, &.{ p, a, .{ p[0] + middle[0] * stretch, p[1] + middle[1] * stretch }, b }, true);
            }
        }
        try self.contour(state.matrix, &.{ p, a, b }, true);
    }

    fn disc(self: *Parser, m: Matrix, center: Point, radius: f32) Error!void {
        var ring: [24]Point = undefined;
        for (&ring, 0..) |*p, i| {
            const angle = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / ring.len;
            p.* = .{ center[0] + radius * @cos(angle), center[1] + radius * @sin(angle) };
        }
        try self.contour(m, &ring, true);
    }
};

fn find(attributes: []const Attribute, name: []const u8) ?[]const u8 {
    for (attributes) |attribute| {
        if (std.mem.eql(u8, attribute.name, name)) return attribute.value;
    }
    return null;
}

fn length(attributes: []const Attribute, name: []const u8, default: f32) Error!f32 {
    return parseLength(find(attributes, name) orelse return default);
}

fn parseLength(text: []const u8) Error!f32 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const body = if (std.mem.endsWith(u8, trimmed, "px")) trimmed[0 .. trimmed.len - 2] else trimmed;
    var numbers: Numbers = .{ .text = body };
    const value = (try numbers.next()) orelse return error.InvalidSvg;
    if (!numbers.atEnd()) return error.InvalidSvg;
    return value;
}

fn parseTransform(text: []const u8) Error!Matrix {
    var out: Matrix = .{ 1, 0, 0, 1, 0, 0 };
    var rest = std.mem.trim(u8, text, " \t\r\n,");
    while (rest.len > 0) {
        const open = std.mem.findScalar(u8, rest, '(') orelse return error.InvalidSvg;
        const close = std.mem.findScalarPos(u8, rest, open, ')') orelse return error.InvalidSvg;
        const Name = enum { matrix, translate, scale, rotate, skewX, skewY };
        const name = std.meta.stringToEnum(Name, std.mem.trim(u8, rest[0..open], " \t\r\n,")) orelse return error.InvalidSvg;
        var v: [6]f32 = @splat(0);
        var count: usize = 0;
        var numbers: Numbers = .{ .text = rest[open + 1 .. close] };
        while (try numbers.next()) |value| : (count += 1) {
            if (count == v.len) return error.InvalidSvg;
            v[count] = value;
        }
        if (count == 0 or (name == .matrix and count != 6)) return error.InvalidSvg;
        const angle = std.math.degreesToRadians(v[0]);
        out = switch (name) {
            .matrix => multiply(out, v),
            .translate => multiply(out, .{ 1, 0, 0, 1, v[0], v[1] }),
            .scale => multiply(out, .{ v[0], 0, 0, if (count > 1) v[1] else v[0], 0, 0 }),
            .rotate => blk: {
                const c = @cos(angle);
                const s = @sin(angle);
                const moved = multiply(out, .{ 1, 0, 0, 1, v[1], v[2] });
                break :blk multiply(multiply(moved, .{ c, s, -s, c, 0, 0 }), .{ 1, 0, 0, 1, -v[1], -v[2] });
            },
            .skewX => multiply(out, .{ 1, 0, @tan(angle), 1, 0, 0 }),
            .skewY => multiply(out, .{ 1, @tan(angle), 0, 1, 0, 0 }),
        };
        rest = std.mem.trim(u8, rest[close + 1 ..], " \t\r\n,");
    }
    return out;
}

fn distance(a: Point, b: Point) f32 {
    return std.math.hypot(a[0] - b[0], a[1] - b[1]);
}

fn direction(a: Point, b: Point) Point {
    const d = @max(1e-9, distance(a, b));
    return .{ (b[0] - a[0]) / d, (b[1] - a[1]) / d };
}

fn mirror(p: Point, center: Point) Point {
    return .{ 2 * center[0] - p[0], 2 * center[1] - p[1] };
}

/// Control point of the cubic curve that equals a quadratic one.
fn blend(end: Point, control: Point) Point {
    return .{ end[0] + (control[0] - end[0]) * 2.0 / 3.0, end[1] + (control[1] - end[1]) * 2.0 / 3.0 };
}

/// Numbers as SVG writes them: separators are optional where a sign or a dot starts the next one.
const Numbers = struct {
    text: []const u8,
    at: usize = 0,

    fn skip(self: *Numbers) void {
        while (self.at < self.text.len) : (self.at += 1) {
            const c = self.text[self.at];
            if (c != ',' and !std.ascii.isWhitespace(c)) return;
        }
    }

    fn atEnd(self: *Numbers) bool {
        self.skip();
        return self.at >= self.text.len;
    }

    fn command(self: *Numbers) ?u8 {
        if (self.atEnd()) return null;
        const c = self.text[self.at];
        if (!std.ascii.isAlphabetic(c)) return null;
        self.at += 1;
        return c;
    }

    /// The flags of an arc may be written without separators.
    fn flag(self: *Numbers) Error!bool {
        if (self.atEnd()) return error.InvalidSvg;
        const c = self.text[self.at];
        if (c != '0' and c != '1') return error.InvalidSvg;
        self.at += 1;
        return c == '1';
    }

    fn need(self: *Numbers) Error!f32 {
        return (try self.next()) orelse error.InvalidSvg;
    }

    fn point(self: *Numbers, base: Point) Error!Point {
        const x = try self.need();
        return .{ base[0] + x, base[1] + try self.need() };
    }

    fn next(self: *Numbers) Error!?f32 {
        if (self.atEnd()) return null;
        const from = self.at;
        const t = self.text;
        var i = from;
        if (t[i] == '+' or t[i] == '-') i += 1;
        var digits: usize = 0;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits += 1;
        if (i < t.len and t[i] == '.') {
            i += 1;
            while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits += 1;
        }
        if (digits == 0) return error.InvalidSvg;
        if (i < t.len and (t[i] == 'e' or t[i] == 'E')) {
            var j = i + 1;
            if (j < t.len and (t[j] == '+' or t[j] == '-')) j += 1;
            if (j < t.len and std.ascii.isDigit(t[j])) {
                while (j < t.len and std.ascii.isDigit(t[j])) j += 1;
                i = j;
            }
        }
        self.at = i;
        const value = std.fmt.parseFloat(f32, t[from..i]) catch return error.InvalidSvg;
        return if (@abs(value) <= 1e7) value else error.InvalidSvg;
    }
};
