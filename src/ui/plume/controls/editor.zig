//! Editor data controls: vector and rotation fields, enum selectors, property rows, a filtered
//! console, an asset grid, curve and gradient editors, and drag and drop.

const std = @import("std");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const theme = @import("../theme.zig");
const skin = @import("../skin.zig");
const tokens = @import("../tokens.zig");
const sync = @import("../sync.zig");
const rounded = @import("../rounded_corners.zig");
const button = @import("button.zig");
const inputs = @import("inputs.zig");
const toggles = @import("toggles.zig");
const layout = @import("layout.zig");

const NumericValue = ui_widgets.events.NumericValue;
const transparent = graphics.Color{ .r = 0, .g = 0, .b = 0, .a = 0 };

fn row(tree: *ui_core.UiTree, th: *const theme.UiTheme, parent: ?usize, gap: f32) !usize {
    return skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{ .direction = .row, .align_items = .center, .padding = 0, .gap = gap, .bg_color = transparent },
    }, .{ .min_height = .{ .metric = .row_height } });
}

// --- Vectors and rotations ---------------------------------------------------------------

/// Creates a row of `N` numeric fields (2 to 4 components), labelled `X`, `Y`, `Z`, `W`.
pub fn vectorInput(
    comptime N: comptime_int,
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    value: [N]f32,
    tag: []const u8,
    level: theme.SurfaceLevel,
) ![N]ui_core.UiNodeId {
    comptime std.debug.assert(N >= 2 and N <= 4);
    const sigils = [_]?tokens.ThemeToken{ .axis_x, .axis_y, .axis_z, null };
    const names = [_][]const u8{ "X", "Y", "Z", "W" };
    const root = try row(tree, th, parent, 6);
    var ids: [N]ui_core.UiNodeId = undefined;
    inline for (0..N) |i| {
        ids[i] = try inputs.numberInput(tree, mgr, th, root, .{
            .value = .{ .f32 = value[i] },
            .sigil_color = sigils[i],
            .axis_label = names[i],
            .width_spec = .{ .grow = 1.0 },
            .tag = tag,
            .level = level,
        });
    }
    return ids;
}

/// Reads the components of a `vectorInput`.
pub fn vectorValue(comptime N: comptime_int, mgr: *ui_widgets.WidgetManager, ids: [N]ui_core.UiNodeId) [N]f32 {
    var out: [N]f32 = @splat(0);
    for (ids, 0..) |id, i| {
        const b = mgr.findByNode(id) orelse continue;
        if (b.behavior == .number_input) out[i] = @floatCast(b.behavior.number_input.value.asF64());
    }
    return out;
}

/// Writes the components of a `vectorInput` without emitting events.
pub fn setVectorValue(comptime N: comptime_int, mgr: *ui_widgets.WidgetManager, ids: [N]ui_core.UiNodeId, value: [N]f32) void {
    for (ids, value) |id, v| {
        const b = mgr.findByNode(id) orelse continue;
        if (b.behavior == .number_input) b.behavior.number_input.value = .{ .f32 = v };
    }
}

/// Quaternion `{ x, y, z, w }` from XYZ Euler angles in degrees.
pub fn quaternionFromEuler(degrees: [3]f32) [4]f32 {
    const half = std.math.pi / 360.0;
    const sx = @sin(degrees[0] * half);
    const cx = @cos(degrees[0] * half);
    const sy = @sin(degrees[1] * half);
    const cy = @cos(degrees[1] * half);
    const sz = @sin(degrees[2] * half);
    const cz = @cos(degrees[2] * half);
    return .{
        sx * cy * cz + cx * sy * sz,
        cx * sy * cz - sx * cy * sz,
        cx * cy * sz + sx * sy * cz,
        cx * cy * cz - sx * sy * sz,
    };
}

/// XYZ Euler angles in degrees from a quaternion `{ x, y, z, w }`.
pub fn eulerFromQuaternion(q: [4]f32) [3]f32 {
    const x, const y, const z, const w = q;
    const deg = 180.0 / std.math.pi;
    const sin_y = std.math.clamp(2 * (x * z + y * w), -1.0, 1.0);
    return .{
        std.math.atan2(2 * (x * w - y * z), 1 - 2 * (x * x + y * y)) * deg,
        std.math.asin(sin_y) * deg,
        std.math.atan2(2 * (z * w - x * y), 1 - 2 * (y * y + z * z)) * deg,
    };
}

// --- Enum selector -----------------------------------------------------------------------

/// Nodes of a `segmented` selector.
pub const SegmentedHandles = struct {
    root: ui_core.UiNodeId,
    items: [layout.max_tabs]ui_core.UiNodeId = undefined,
    count: usize = 0,

    /// Index of the chosen segment.
    pub fn selected(self: *const SegmentedHandles, tree: *const ui_core.UiTree) usize {
        for (self.items[0..self.count], 0..) |id, i| {
            const idx = tree.resolveId(id) orelse continue;
            if (tree.nodes.items[idx].selected) return i;
        }
        return 0;
    }
};

/// Creates a single-choice segmented control, reporting `.value_index` on `root`.
pub fn segmented(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    labels: []const []const u8,
    selected: usize,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !SegmentedHandles {
    if (labels.len > layout.max_tabs) return error.TooManyItems;
    const root = try row(tree, th, parent, 1);
    tree.nodes.items[root].role = .tab_list;
    var handles = SegmentedHandles{ .root = tree.idOf(root).? };
    for (labels, 0..) |label, i| {
        const meta = try button.button(tree, mgr, th, root, .{ .label = label, .level = level, .width_spec = .{ .grow = 1.0 } });
        tree.nodes.items[tree.resolveId(meta.node).?].selected = i == selected;
        _ = try mgr.attach(meta.node, tag, .{ .tabs = .{ .active_tab = i, .list = handles.root } });
        try sync.bind(mgr, th, tree, meta.node, .{ .tab = meta });
        handles.items[i] = meta.node;
        handles.count += 1;
    }
    return handles;
}

/// A `segmented` control with one segment per field of the enum `E`.
pub fn enumSelector(
    comptime E: type,
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    value: E,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !SegmentedHandles {
    const names = comptime std.meta.fieldNames(E);
    var labels: [names.len][]const u8 = undefined;
    var chosen: usize = 0;
    inline for (names, 0..) |name, i| {
        labels[i] = name;
        if (value == @field(E, name)) chosen = i;
    }
    return segmented(tree, mgr, th, parent, &labels, chosen, tag, level);
}

// --- Property rows -----------------------------------------------------------------------

/// Nodes of a `propertyRow`. Put the editing widget in `value`.
pub const PropertyRow = struct {
    root: usize,
    value: usize,
    reset: ui_core.UiNodeId,
};

/// Creates an inspector row: a name column, a value slot and a reset button. The button starts
/// hidden: show it while the property differs from its default and check
/// `WidgetManager.activated` on it.
pub fn propertyRow(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    name: []const u8,
    level: theme.SurfaceLevel,
) !PropertyRow {
    const root = try row(tree, th, parent, 6);
    _ = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .label,
        .text = name,
        .style = .{ .width = 110, .min_height = 16, .padding = 0, .bg_color = transparent, .text_color = th.color(.text_dim, level), .text_ref = theme.ref(.text_dim, level) },
    }, .{ .part = .property_label, .font = .font_small });
    const value = try skin.create(tree, th, root, .{
        .id = "",
        .kind = .panel,
        .style = .{ .direction = .column, .width_spec = .{ .grow = 1.0 }, .padding = 0, .gap = 4, .bg_color = transparent },
    }, .{});
    const reset = try button.button(tree, mgr, th, root, .{ .label = "R", .variant = .plain, .level = level });
    const idx = tree.resolveId(reset.node).?;
    tree.nodes.items[idx].style.width = th.metrics.row_height;
    skin.rebase(tree, idx);
    tree.setVisibility(idx, false);
    return .{ .root = root, .value = value, .reset = reset.node };
}

const ResetSync = struct {
    input: ui_core.UiNodeId,
    default: f64,

    fn run(self: *ResetSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const idx = ctx.tree.resolveId(node.?) orelse return;
        const b = ctx.manager.findByNode(self.input) orelse return;
        if (b.behavior != .number_input) return;
        const current = b.behavior.number_input.value;
        if (ctx.manager.activated(node.?)) {
            const next = NumericValue.fromF64(current, self.default);
            b.behavior.number_input.value = next;
            ctx.manager.undo_history.push(.{ .widget_numeric = .{ .node = self.input, .prev = current, .next = next } });
            ctx.manager.event_queue.push(.{ .node = self.input, .tag = b.tag, .payload = .{ .value_numeric = next } }) catch {};
        }
        ctx.tree.setVisibility(idx, b.behavior.number_input.value.asF64() != self.default);
    }
};

/// A `propertyRow` holding a numeric field whose reset button restores `default`, with undo.
pub fn numberProperty(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    name: []const u8,
    value: f32,
    default: f32,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !struct { row: PropertyRow, input: ui_core.UiNodeId } {
    const prop = try propertyRow(tree, mgr, th, parent, name, level);
    const input = try inputs.numberInput(tree, mgr, th, prop.value, .{ .value = .{ .f32 = value }, .tag = tag, .level = level });
    tree.setVisibility(tree.resolveId(prop.reset).?, value != default);
    try mgr.addSync(ResetSync, prop.reset, .{ .input = input, .default = default }, ResetSync.run);
    return .{ .row = prop, .input = input };
}

// --- Console -----------------------------------------------------------------------------

/// Severity of a console entry.
pub const LogLevel = enum { info, warning, err };

/// Bounded log storage owned by the application and shown by `console`.
pub const LogModel = struct {
    /// Longest message kept, in bytes; longer ones are cut at a code point boundary.
    pub const max_message = 160;
    pub const capacity = 512;

    const Entry = struct { level: LogLevel, len: u8, text: [max_message]u8 };

    entries: [capacity]Entry = undefined,
    head: usize = 0,
    len: usize = 0,
    revision: u64 = 0,
    show: std.EnumArray(LogLevel, bool) = .initFill(true),

    /// Appends a message, discarding the oldest one when full.
    pub fn append(self: *LogModel, level: LogLevel, message: []const u8) void {
        const slot = (self.head + self.len) % capacity;
        const n = ui_core.UiTree.utf8Floor(message, @min(message.len, max_message));
        self.entries[slot] = .{ .level = level, .len = @intCast(n), .text = undefined };
        @memcpy(self.entries[slot].text[0..n], message[0..n]);
        if (self.len < capacity) self.len += 1 else self.head = (self.head + 1) % capacity;
        self.revision +%= 1;
    }

    /// Removes every entry.
    pub fn clear(self: *LogModel) void {
        self.head = 0;
        self.len = 0;
        self.revision +%= 1;
    }

    /// Number of entries passing the level filters.
    pub fn visibleCount(self: *const LogModel) usize {
        var n: usize = 0;
        for (0..self.len) |i| {
            if (self.show.get(self.entries[(self.head + i) % capacity].level)) n += 1;
        }
        return n;
    }

    fn visibleAt(self: *const LogModel, index: usize) ?*const Entry {
        var n: usize = 0;
        for (0..self.len) |i| {
            const entry = &self.entries[(self.head + i) % capacity];
            if (!self.show.get(entry.level)) continue;
            if (n == index) return entry;
            n += 1;
        }
        return null;
    }
};

fn fillLogRow(context: ?*anyopaque, tree: *ui_core.UiTree, node: usize, index: usize) void {
    const model: *const LogModel = @ptrCast(@alignCast(context.?));
    const entry = model.visibleAt(index) orelse return;
    const prefix = switch (entry.level) {
        .info => "",
        .warning => "[warn] ",
        .err => "[error] ",
    };
    var buf: [LogModel.max_message + 8]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix, entry.text[0..entry.len] }) catch return;
    tree.setNodeText(node, text) catch {};
}

const ConsoleSync = struct {
    model: *LogModel,
    list: layout.VirtualList,
    filters: [3]ui_core.UiNodeId,
    seen: ?u64 = null,

    fn run(self: *ConsoleSync, ctx: *const ui_widgets.SyncContext, _: ?ui_core.UiNodeId) void {
        var filtered = false;
        for (std.enums.values(LogLevel), self.filters) |level, id| {
            const b = ctx.manager.findByNode(id) orelse continue;
            if (b.behavior != .checkbox) continue;
            const on = b.behavior.checkbox.checked;
            if (self.model.show.get(level) != on) {
                self.model.show.set(level, on);
                filtered = true;
            }
        }
        if (!filtered and self.seen != null and self.seen.? == self.model.revision) return;
        self.seen = self.model.revision;
        self.list.setCount(ctx.manager, self.model.visibleCount());
    }
};

/// Creates a log view with per-level filter checkboxes over a virtualized list. `model` must
/// outlive the returned nodes.
pub fn console(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    model: *LogModel,
    height_px: f32,
    level: theme.SurfaceLevel,
) !struct { root: usize, list: layout.VirtualList, filters: [3]ui_core.UiNodeId } {
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{ .direction = .column, .width_spec = .{ .grow = 1.0 }, .padding = 0, .gap = 4, .bg_color = transparent },
    }, .{ .part = .console });
    const bar = try row(tree, th, root, 12);
    const labels = [3][]const u8{ "Info", "Warnings", "Errors" };
    var filters: [3]ui_core.UiNodeId = undefined;
    for (labels, std.enums.values(LogLevel), 0..) |label, severity, i| {
        const meta = try toggles.checkbox(tree, mgr, th, bar, .{ .label = label, .checked = model.show.get(severity), .level = level });
        filters[i] = meta.root;
    }
    const list = try layout.virtualList(tree, mgr, th, root, .{
        .count = model.visibleCount(),
        .row_height = 18,
        .height = height_px,
        .level = level,
        .context = model,
        .fill = fillLogRow,
    });
    try mgr.addSync(ConsoleSync, tree.idOf(root).?, .{ .model = model, .list = list, .filters = filters }, ConsoleSync.run);
    return .{ .root = root, .list = list, .filters = filters };
}

// --- Asset grid --------------------------------------------------------------------------

/// One tile of an `assetGrid`.
pub const Asset = struct {
    label: []const u8,
    /// Thumbnail texture, or `0` to draw `icon`.
    texture_id: u64 = 0,
    icon: graphics.IconKind = .file,
};

/// Creates a grid of selectable thumbnails. Selection reports `.value_index` on `root`, a
/// second click or `Enter` on the selected tile emits `.activate` on the tile.
pub fn assetGrid(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    assets: []const Asset,
    columns: usize,
    tag: []const u8,
    level: theme.SurfaceLevel,
    tiles: []ui_core.UiNodeId,
) !ui_core.UiNodeId {
    if (tiles.len < assets.len) return error.TooManyItems;
    const root = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .panel,
        .style = .{ .direction = .column, .padding = 4, .gap = 6, .bg_color = th.color(.pane_body_bg, level), .bg_ref = theme.ref(.pane_body_bg, level) },
    }, .{ .part = .asset_grid });
    const root_id = tree.idOf(root).?;
    const per_row = @max(1, columns);
    var line: usize = 0;
    for (assets, 0..) |asset, i| {
        if (i % per_row == 0) line = try row(tree, th, root, 6);
        const tile = try skin.create(tree, th, line, .{
            .id = "",
            .kind = .button,
            .focusable = true,
            .cursor = .pointer,
            .style = .{
                .direction = .column,
                .align_items = .center,
                .width = 76,
                .height = 84,
                .padding = 4,
                .gap = 4,
                .bg_color = transparent,
            },
        }, .{ .part = .asset_tile, .radius = .{ .metric = .corner_radius } });
        _ = try skin.create(tree, th, tile, .{
            .id = "",
            .kind = .custom,
            .pickable = false,
            .style = .{ .width = 48, .height = 48, .min_height = 48, .padding = 0, .bg_color = transparent, .icon_ref = theme.ref(.text_dim, level) },
            .paint_extra = if (asset.texture_id != 0)
                .{ .image = .{ .texture_id = asset.texture_id, .width = 48, .height = 48 } }
            else
                .{ .icon = .{ .kind = asset.icon, .size = 36, .color = th.color(.text_dim, level) } },
        }, .{ .part = .icon });
        _ = try skin.create(tree, th, tile, .{
            .id = "",
            .kind = .label,
            .pickable = false,
            .text = asset.label,
            .style = .{ .padding = 0, .min_height = 14, .bg_color = transparent, .text_align = .center, .text_overflow = .ellipsis, .width_spec = .{ .percent = 100 }, .text_color = th.color(.text_main, level), .text_ref = theme.ref(.text_main, level) },
        }, .{ .part = .asset_label, .font = .font_small });
        const id = tree.idOf(tile).?;
        _ = try mgr.attach(id, tag, .{ .tabs = .{ .active_tab = i, .list = root_id, .activate_on_press = false } });
        try mgr.addSync(TileSync, id, .{ .th = th, .level = level }, TileSync.run);
        tiles[i] = id;
    }
    return root_id;
}

const TileSync = struct {
    th: *const theme.UiTheme,
    level: theme.SurfaceLevel,
    was_selected: bool = false,

    fn run(self: *TileSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const idx = ctx.tree.resolveId(node.?) orelse return;
        const n = &ctx.tree.nodes.items[idx];
        // The first click selects a tile; using it again opens it.
        const clicked = n.hovered and ctx.input.wasMouseClicked(.left);
        const entered = ctx.tree.focused_node == idx and ctx.input.wasKeyPressed(window.KeyCode.enter);
        if (self.was_selected and !n.disabled and (clicked or entered)) {
            const tag = if (ctx.manager.findByNode(node.?)) |b| b.tag else "";
            ctx.manager.event_queue.push(.{ .node = node.?, .tag = tag, .payload = .{ .activate = {} } }) catch {};
        }
        self.was_selected = n.selected;
        const s: skin.States = .of(n);
        skin.open(ctx.tree, idx);
        skin.paint(ctx.tree, idx, self.th, .bg, if (s.checked) .item_selected else if (s.hovered) .item_hover else null, self.level);
        if (s.checked) skin.emphasize(ctx.tree, idx, &.{.bg});
        skin.close(ctx.tree, idx, s);
    }
};

// --- Curve and gradient editors ----------------------------------------------------------

/// Piecewise linear curve over `[0, 1]`, owned by the application.
pub const Curve = struct {
    pub const capacity = 32;

    points: [capacity][2]f32 = undefined,
    len: usize = 0,
    revision: u64 = 0,

    /// The identity ramp from `(0, 0)` to `(1, 1)`.
    pub fn linear() Curve {
        var c = Curve{};
        c.points[0] = .{ 0, 0 };
        c.points[1] = .{ 1, 1 };
        c.len = 2;
        return c;
    }

    /// Value at `x`, clamped to the first and last points.
    pub fn evaluate(self: *const Curve, x: f32) f32 {
        if (self.len == 0) return 0;
        if (x <= self.points[0][0]) return self.points[0][1];
        for (1..self.len) |i| {
            const a = self.points[i - 1];
            const b = self.points[i];
            if (x > b[0]) continue;
            const span = b[0] - a[0];
            return if (span <= 0) b[1] else a[1] + (b[1] - a[1]) * (x - a[0]) / span;
        }
        return self.points[self.len - 1][1];
    }

    /// Inserts a point keeping `x` order and returns its index.
    pub fn insert(self: *Curve, x: f32, y: f32) !usize {
        if (self.len >= capacity) return error.TooManyItems;
        var i: usize = 0;
        while (i < self.len and self.points[i][0] < x) i += 1;
        std.mem.copyBackwards([2]f32, self.points[i + 1 .. self.len + 1], self.points[i..self.len]);
        self.points[i] = .{ std.math.clamp(x, 0, 1), std.math.clamp(y, 0, 1) };
        self.len += 1;
        self.revision +%= 1;
        return i;
    }

    /// Removes an interior point; the end points stay.
    pub fn remove(self: *Curve, index: usize) void {
        if (index == 0 or index + 1 >= self.len) return;
        std.mem.copyForwards([2]f32, self.points[index .. self.len - 1], self.points[index + 1 .. self.len]);
        self.len -= 1;
        self.revision +%= 1;
    }

    /// Moves a point between its neighbours; the end points only move vertically.
    pub fn move(self: *Curve, index: usize, x: f32, y: f32) void {
        if (index >= self.len) return;
        const end = index == 0 or index + 1 == self.len;
        const nx = if (end) self.points[index][0] else std.math.clamp(x, self.points[index - 1][0], self.points[index + 1][0]);
        self.points[index] = .{ nx, std.math.clamp(y, 0, 1) };
        self.revision +%= 1;
    }
};

/// Colour ramp over `[0, 1]`, owned by the application.
pub const Gradient = struct {
    pub const capacity = 16;
    pub const Stop = struct { position: f32, color: graphics.Color };

    stops: [capacity]Stop = undefined,
    len: usize = 0,
    /// Stop edited by the pointer and by `setActiveColor`.
    active: usize = 0,
    revision: u64 = 0,

    /// A two-stop ramp.
    pub fn between(from: graphics.Color, to: graphics.Color) Gradient {
        var g = Gradient{};
        g.stops[0] = .{ .position = 0, .color = from };
        g.stops[1] = .{ .position = 1, .color = to };
        g.len = 2;
        return g;
    }

    /// Colour at `x`, clamped to the first and last stops.
    pub fn sample(self: *const Gradient, x: f32) graphics.Color {
        if (self.len == 0) return transparent;
        if (x <= self.stops[0].position) return self.stops[0].color;
        for (1..self.len) |i| {
            const a = self.stops[i - 1];
            const b = self.stops[i];
            if (x > b.position) continue;
            const t = if (b.position > a.position) (x - a.position) / (b.position - a.position) else 1;
            return .{
                .r = a.color.r + (b.color.r - a.color.r) * t,
                .g = a.color.g + (b.color.g - a.color.g) * t,
                .b = a.color.b + (b.color.b - a.color.b) * t,
                .a = a.color.a + (b.color.a - a.color.a) * t,
            };
        }
        return self.stops[self.len - 1].color;
    }

    /// Inserts a stop with the colour the ramp already has there and selects it.
    pub fn insert(self: *Gradient, position: f32) !void {
        if (self.len >= capacity) return error.TooManyItems;
        const x = std.math.clamp(position, 0, 1);
        const color = self.sample(x);
        var i: usize = 0;
        while (i < self.len and self.stops[i].position < x) i += 1;
        std.mem.copyBackwards(Stop, self.stops[i + 1 .. self.len + 1], self.stops[i..self.len]);
        self.stops[i] = .{ .position = x, .color = color };
        self.len += 1;
        self.active = i;
        self.revision +%= 1;
    }

    /// Removes the selected stop while at least two remain.
    pub fn removeActive(self: *Gradient) void {
        if (self.len <= 2 or self.active >= self.len) return;
        std.mem.copyForwards(Stop, self.stops[self.active .. self.len - 1], self.stops[self.active + 1 .. self.len]);
        self.len -= 1;
        self.active = @min(self.active, self.len - 1);
        self.revision +%= 1;
    }

    /// Recolours the selected stop, for example from a `colorInput`.
    pub fn setActiveColor(self: *Gradient, color: graphics.Color) void {
        if (self.active >= self.len) return;
        self.stops[self.active].color = color;
        self.revision +%= 1;
    }

    fn moveActive(self: *Gradient, position: f32) void {
        const i = self.active;
        const low: f32 = if (i == 0) 0 else self.stops[i - 1].position;
        const high: f32 = if (i + 1 >= self.len) 1 else self.stops[i + 1].position;
        self.stops[i].position = std.math.clamp(position, low, high);
        self.revision +%= 1;
    }
};

const grab_radius = 0.06;

fn pointerArea(tree: *ui_core.UiTree, mgr: *ui_widgets.WidgetManager, th: *const theme.UiTheme, parent: ?usize, width: f32, height: f32, tag: []const u8, level: theme.SurfaceLevel) !ui_core.UiNodeId {
    const area = try skin.create(tree, th, parent, .{
        .id = "",
        .kind = .custom,
        .focusable = true,
        .cursor = .pointer,
        .style = .{ .width = width, .height = height, .min_height = height, .padding = 0, .bg_color = th.color(.field_bg, level), .bg_ref = theme.ref(.field_bg, level), .border_color = th.color(.field_border, level), .border_ref = theme.ref(.field_border, level), .border_widths = .{ 1, 1, 1, 1 } },
    }, .{ .part = .canvas_area });
    const id = tree.idOf(area).?;
    _ = try mgr.attach(id, tag, .{ .color_plane = .{} });
    tree.nodes.items[area].role = .custom;
    return id;
}

fn dot(out: *std.ArrayList(graphics.DrawCommand), allocator: std.mem.Allocator, x: f32, y: f32, size: f32, color: graphics.Color) !void {
    try out.append(allocator, .{ .rect = .{ .x = x - size / 2, .y = y - size / 2, .width = size, .height = size, .color = color } });
}

fn paintCurve(context: ?*anyopaque, rect: ui_core.Rect, out: *std.ArrayList(graphics.DrawCommand), allocator: std.mem.Allocator) !void {
    const state: *const CurveSync = @ptrCast(@alignCast(context.?));
    const curve = state.curve;
    const line = state.line;
    const steps: usize = @intFromFloat(std.math.clamp(rect.width, 8, 512));
    for (0..steps + 1) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        try dot(out, allocator, rect.x + t * rect.width, rect.y + (1 - curve.evaluate(t)) * rect.height, 2, line);
    }
    for (curve.points[0..curve.len]) |p| {
        try dot(out, allocator, rect.x + p[0] * rect.width, rect.y + (1 - p[1]) * rect.height, 7, line);
    }
}

const CurveSync = struct {
    curve: *Curve,
    /// Theme colour of the line, refreshed every frame.
    line: graphics.Color,
    level: theme.SurfaceLevel,
    active: ?usize = null,
    seen: u64 = 0,

    fn run(self: *CurveSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const id = node.?;
        const idx = ctx.tree.resolveId(id) orelse return;
        for (ctx.manager.eventsSlice()) |ev| {
            if (ev.payload != .value_vec2 or !std.meta.eql(ev.node, id)) continue;
            const x: f32 = @floatCast(ev.payload.value_vec2[0]);
            const y: f32 = @floatCast(ev.payload.value_vec2[1]);
            if (self.active == null) {
                // A press picks the nearest point, or adds one where there is none.
                var best: f32 = grab_radius;
                for (self.curve.points[0..self.curve.len], 0..) |p, i| {
                    const d = std.math.hypot(p[0] - x, p[1] - y);
                    if (d < best) {
                        best = d;
                        self.active = i;
                    }
                }
                if (self.active == null) self.active = self.curve.insert(x, y) catch null;
            }
            if (self.active) |i| self.curve.move(i, x, y);
            if (ev.is_final) self.active = null;
        }
        if (ctx.tree.focused_node == idx and ctx.input.wasKeyPressed(window.KeyCode.delete)) {
            // Delete removes the point nearest to the last pointer position.
            if (ctx.manager.findByNode(id)) |b| {
                const at = [2]f32{ b.behavior.color_plane.x_val, b.behavior.color_plane.y_val };
                for (self.curve.points[0..self.curve.len], 0..) |p, i| {
                    if (std.math.hypot(p[0] - at[0], p[1] - at[1]) < grab_radius) {
                        self.curve.remove(i);
                        break;
                    }
                }
            }
        }
        if (skin.inheritedTheme(ctx.tree, idx)) |th| {
            const line = th.color(.plot_line, self.level);
            if (!std.meta.eql(line, self.line)) {
                self.line = line;
                ctx.tree.markPaintDirty();
            }
        }
        if (self.seen != self.curve.revision) {
            self.seen = self.curve.revision;
            ctx.tree.markPaintDirty();
        }
    }
};

/// Creates a curve editor: click to add a point, drag to move it, `Delete` to remove it.
/// `curve` must outlive the returned node.
pub fn curveEditor(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    curve: *Curve,
    width: f32,
    height: f32,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !ui_core.UiNodeId {
    const id = try pointerArea(tree, mgr, th, parent, width, height, tag, level);
    try mgr.addSync(CurveSync, id, .{
        .curve = curve,
        .line = th.color(.plot_line, level),
        .level = level,
        .seen = curve.revision,
    }, CurveSync.run);
    const node = &tree.nodes.items[tree.resolveId(id).?];
    node.on_render = paintCurve;
    node.on_render_ctx = mgr.syncState(CurveSync, id).?;
    return id;
}

fn paintGradient(context: ?*anyopaque, rect: ui_core.Rect, out: *std.ArrayList(graphics.DrawCommand), allocator: std.mem.Allocator) !void {
    const gradient: *const Gradient = @ptrCast(@alignCast(context.?));
    const columns = 64;
    const step = rect.width / columns;
    for (0..columns) |i| {
        const t = (@as(f32, @floatFromInt(i)) + 0.5) / columns;
        try out.append(allocator, .{ .rect = .{ .x = rect.x + @as(f32, @floatFromInt(i)) * step, .y = rect.y, .width = step, .height = rect.height * 0.7, .color = gradient.sample(t) } });
    }
    for (gradient.stops[0..gradient.len], 0..) |stop, i| {
        const x = rect.x + stop.position * rect.width;
        const y = rect.y + rect.height * 0.85;
        const size: f32 = if (i == gradient.active) 11 else 8;
        try dot(out, allocator, x, y, size, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
        try dot(out, allocator, x, y, size - 3, stop.color);
    }
}

const GradientSync = struct {
    gradient: *Gradient,
    dragging: bool = false,
    seen: u64 = 0,

    fn run(self: *GradientSync, ctx: *const ui_widgets.SyncContext, node: ?ui_core.UiNodeId) void {
        const id = node.?;
        const idx = ctx.tree.resolveId(id) orelse return;
        for (ctx.manager.eventsSlice()) |ev| {
            if (ev.payload != .value_vec2 or !std.meta.eql(ev.node, id)) continue;
            const x: f32 = @floatCast(ev.payload.value_vec2[0]);
            if (!self.dragging) {
                self.dragging = true;
                var best: f32 = grab_radius;
                var found: ?usize = null;
                for (self.gradient.stops[0..self.gradient.len], 0..) |stop, i| {
                    if (@abs(stop.position - x) < best) {
                        best = @abs(stop.position - x);
                        found = i;
                    }
                }
                if (found) |i| self.gradient.active = i else self.gradient.insert(x) catch {};
            }
            self.gradient.moveActive(x);
            if (ev.is_final) self.dragging = false;
        }
        if (ctx.tree.focused_node == idx and ctx.input.wasKeyPressed(window.KeyCode.delete)) self.gradient.removeActive();
        if (self.seen != self.gradient.revision) {
            self.seen = self.gradient.revision;
            ctx.tree.markPaintDirty();
        }
    }
};

/// Creates a gradient editor: click to add or select a stop, drag to move it, `Delete` to
/// remove it. `gradient` must outlive the returned node.
pub fn gradientEditor(
    tree: *ui_core.UiTree,
    mgr: *ui_widgets.WidgetManager,
    th: *const theme.UiTheme,
    parent: ?usize,
    gradient: *Gradient,
    width: f32,
    height: f32,
    tag: []const u8,
    level: theme.SurfaceLevel,
) !ui_core.UiNodeId {
    const id = try pointerArea(tree, mgr, th, parent, width, height, tag, level);
    const node = &tree.nodes.items[tree.resolveId(id).?];
    node.on_render = paintGradient;
    node.on_render_ctx = gradient;
    try mgr.addSync(GradientSync, id, .{ .gradient = gradient, .seen = gradient.revision }, GradientSync.run);
    return id;
}

// --- Drag and drop -----------------------------------------------------------------------

/// A completed drop.
pub const Drop = struct {
    payload: ui_core.drag_drop.DragPayload,
    source: ui_core.UiNodeId,
    target: ui_core.UiNodeId,
};

/// Drag and drop coordinator owned by the application. Call `install` once, then register the
/// draggable and receiving nodes and read `take` every frame.
pub const DragAndDrop = struct {
    pub const capacity = 64;
    const Source = struct { node: ui_core.UiNodeId, payload: ui_core.drag_drop.DragPayload, label: []const u8 };
    const Target = struct { node: ui_core.UiNodeId, kind: u32 };

    state: ui_core.drag_drop.DragDropState = .{},
    sources: [capacity]Source = undefined,
    source_count: usize = 0,
    targets: [capacity]Target = undefined,
    target_count: usize = 0,
    proxy: ?ui_core.UiNodeId = null,
    dropped: ?Drop = null,
    label: []const u8 = "",

    const Hook = struct {
        dnd: *DragAndDrop,

        fn run(self: *Hook, ctx: *const ui_widgets.SyncContext, _: ?ui_core.UiNodeId) void {
            self.dnd.update(ctx.tree, ctx.input);
        }
    };

    /// Connects the coordinator to the widget frame. It must outlive the manager's hooks.
    pub fn install(self: *DragAndDrop, mgr: *ui_widgets.WidgetManager) !void {
        try mgr.addSync(Hook, null, .{ .dnd = self }, Hook.run);
    }

    /// Makes `node` draggable. `label` is shown next to the pointer and must outlive the source.
    pub fn addSource(self: *DragAndDrop, node: ui_core.UiNodeId, payload: ui_core.drag_drop.DragPayload, label: []const u8) !void {
        if (self.source_count >= capacity) return error.TooManyItems;
        self.sources[self.source_count] = .{ .node = node, .payload = payload, .label = label };
        self.source_count += 1;
    }

    /// Lets `node` receive payloads of `kind`.
    pub fn addTarget(self: *DragAndDrop, node: ui_core.UiNodeId, kind: u32) !void {
        if (self.target_count >= capacity) return error.TooManyItems;
        self.targets[self.target_count] = .{ .node = node, .kind = kind };
        self.target_count += 1;
    }

    /// Returns and clears the drop completed last.
    pub fn take(self: *DragAndDrop) ?Drop {
        defer self.dropped = null;
        return self.dropped;
    }

    fn targetAt(self: *const DragAndDrop, tree: *const ui_core.UiTree, x: f32, y: f32) ?ui_core.UiNodeId {
        const hit = tree.hitTest(x, y) orelse return null;
        for (self.targets[0..self.target_count]) |t| {
            if (t.kind != self.state.payload.kind) continue;
            const idx = tree.resolveId(t.node) orelse continue;
            if (tree.isInSubtree(hit, idx)) return t.node;
        }
        return null;
    }

    fn update(self: *DragAndDrop, tree: *ui_core.UiTree, input: *const window.InputService) void {
        if (input.wasMouseClicked(.left)) {
            const hit = tree.hitTest(input.mouse_x, input.mouse_y) orelse return;
            for (self.sources[0..self.source_count]) |s| {
                const idx = tree.resolveId(s.node) orelse continue;
                if (!tree.isInSubtree(hit, idx)) continue;
                self.state.beginDrag(s.node, s.payload, input.mouse_x, input.mouse_y);
                self.label = s.label;
                return;
            }
            return;
        }
        if (!self.state.active) return;
        const escaped = input.wasKeyPressed(window.KeyCode.escape);
        if (!escaped) self.state.updateDrag(input.mouse_x, input.mouse_y, self.targetAt(tree, input.mouse_x, input.mouse_y));
        if (escaped or !input.isMouseDown(.left)) {
            if (!escaped and self.state.threshold_met) {
                if (self.state.hover_target) |target| {
                    self.dropped = .{ .payload = self.state.payload, .source = self.state.source_node.?, .target = target };
                }
            }
            self.state.cancelDrag();
            if (self.proxy) |p| {
                if (tree.resolveId(p)) |idx| tree.removeSubtree(idx);
                self.proxy = null;
            }
            return;
        }
        if (!self.state.threshold_met) return;
        if (self.proxy == null) {
            const idx = skin.createInherited(tree, null, .{
                .id = "",
                .kind = .label,
                .pickable = false,
                .text = self.label,
                .style = .{ .position = .absolute, .layer = .overlay, .width = 120, .height = 20, .padding = 2, .bg_color = .{ .r = 0.1, .g = 0.1, .b = 0.12, .a = 0.9 }, .text_color = .{ .r = 1, .g = 1, .b = 1, .a = 1 } },
            }, .{ .part = .drag_ghost }) catch return;
            skin.setOwner(tree, idx, tree.resolveId(self.state.source_node.?));
            self.proxy = tree.idOf(idx);
        }
        if (tree.resolveId(self.proxy.?)) |idx| {
            tree.nodes.items[idx].style.left = input.mouse_x + 12;
            tree.nodes.items[idx].style.top = input.mouse_y + 8;
            tree.markLayoutDirty();
        }
    }
};
