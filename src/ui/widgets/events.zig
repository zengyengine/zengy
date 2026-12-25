//! Typed Headless Widget Events & Shared Value Types (`official.ui.widgets`).

const std = @import("std");
const ui_core = @import("ui_core");
const graphics = @import("graphics");

/// Numeric storage formats supported by `NumberInputBehavior`.
pub const NumericFormat = enum {
    f32,
    f64,
    i32,
    i64,
};

/// Tagged union carrying a typed numeric value.
pub const NumericValue = union(NumericFormat) {
    f32: f32,
    f64: f64,
    i32: i32,
    i64: i64,

    /// Converts the active variant to `f64` for uniform math.
    pub fn asF64(self: NumericValue) f64 {
        return switch (self) {
            .f32 => |v| @floatCast(v),
            .f64 => |v| v,
            .i32 => |v| @floatFromInt(v),
            .i64 => |v| @floatFromInt(v),
        };
    }

    /// Constructs a `NumericValue` of `fmt` from an `f64`.
    pub fn fromF64(fmt: NumericFormat, v: f64) NumericValue {
        return switch (fmt) {
            .f32 => .{ .f32 = @floatCast(std.math.clamp(v, -@as(f64, std.math.floatMax(f32)), @as(f64, std.math.floatMax(f32)))) },
            .f64 => .{ .f64 = v },
            .i32 => .{ .i32 = @intFromFloat(@round(std.math.clamp(v, @as(f64, std.math.minInt(i32)), @as(f64, std.math.maxInt(i32))))) },
            .i64 => .{ .i64 = saturateI64(v) },
        };
    }

    fn saturateI64(v: f64) i64 {
        if (std.math.isNan(v)) return 0;
        const rounded = @round(v);
        // 2^63 is exactly representable; `maxInt(i64)` itself is not.
        if (rounded >= 9223372036854775808.0) return std.math.maxInt(i64);
        if (rounded <= -9223372036854775808.0) return std.math.minInt(i64);
        return @intFromFloat(rounded);
    }
};

/// Optional inclusive bounds for sliders and numeric inputs.
pub const NumericRange = struct {
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),

    /// Clamps `v` into `[min, max]`.
    pub fn clamp(self: NumericRange, v: f64) f64 {
        return @max(self.min, @min(self.max, v));
    }
};

/// How a numeric input shows its value: `value * scale`, followed by `suffix`.
pub const NumericUnits = struct {
    /// Text after the number, including a space if wanted. It must outlive the widget.
    suffix: []const u8 = "",
    /// Displayed amount for a value of `1`.
    scale: f64 = 1,

    /// Shows an angle stored in radians as degrees.
    pub const degrees: NumericUnits = .{ .suffix = " deg", .scale = 180.0 / std.math.pi };
    /// Shows a fraction as a percentage.
    pub const percent: NumericUnits = .{ .suffix = "%", .scale = 100 };
    pub const meters: NumericUnits = .{ .suffix = " m" };
    pub const seconds: NumericUnits = .{ .suffix = " s" };

    /// Converts typed text to a value. The suffix is optional. Returns `null` for anything that
    /// is not a finite number.
    pub fn parse(self: NumericUnits, text: []const u8) ?f64 {
        var body = std.mem.trim(u8, text, " \t");
        const suffix = std.mem.trim(u8, self.suffix, " \t");
        if (suffix.len > 0 and body.len > suffix.len and std.ascii.eqlIgnoreCase(body[body.len - suffix.len ..], suffix)) {
            body = std.mem.trim(u8, body[0 .. body.len - suffix.len], " \t");
        }
        const shown = std.fmt.parseFloat(f64, body) catch return null;
        const value = shown / self.scale;
        return if (std.math.isFinite(value)) value else null;
    }
};

/// Limits and rounding of a numeric input. Typing may go beyond `soft` but never beyond `hard`.
pub const NumericRules = struct {
    hard: NumericRange = .{},
    /// Range for dragging, the arrow keys and the step buttons.
    soft: ?NumericRange = null,
    step: f64 = 0,
    /// Round dragged and stepped values to multiples of `step`, counted from the lowest limit.
    snap_to_step: bool = false,
    /// Continue at the other end when a value leaves `hard`, for angles and other cycles.
    wrap: bool = false,

    /// Value for a typed number.
    pub fn typed(self: NumericRules, v: f64, integer: bool) f64 {
        return if (self.cycle(integer)) |span| wrapInto(v, self.hard.min, span) else self.hard.clamp(v);
    }

    /// Value for a dragged or stepped number. `from` is the value before the gesture: a value that
    /// was typed beyond `soft` does not jump when the gesture starts.
    pub fn stepped(self: NumericRules, v: f64, from: f64, integer: bool) f64 {
        var out = v;
        if (self.snap_to_step and self.step > 0) {
            const low = if (self.soft) |s| s.min else self.hard.min;
            const origin = if (std.math.isFinite(low)) low else 0;
            out = origin + @round((v - origin) / self.step) * self.step;
        }
        if (self.cycle(integer)) |span| return wrapInto(out, self.hard.min, span);
        if (self.soft) |s| out = @max(@min(s.min, from), @min(@max(s.max, from), out));
        return self.hard.clamp(out);
    }

    fn cycle(self: NumericRules, integer: bool) ?f64 {
        if (!self.wrap) return null;
        // Integers include both ends, so the number after `max` is `min`.
        const span = self.hard.max - self.hard.min + @as(f64, if (integer) 1 else 0);
        return if (std.math.isFinite(span) and span > 0) span else null;
    }

    fn wrapInto(v: f64, min: f64, span: f64) f64 {
        return min + @mod(v - min, span);
    }
};

/// Orientation for sliders, scrollbars, and split panes.
pub const ControlOrientation = enum {
    horizontal,
    vertical,
};

/// Behavior when clicking the slider track outside the thumb.
pub const TrackClick = enum {
    drag,
    step,
    snap,
};

/// Preferred side of an anchor element for popover placement.
pub const PopoverSide = enum {
    top,
    bottom,
    left,
    right,

    /// Returns the opposite side for viewport collision flipping.
    pub fn mirror(self: PopoverSide) PopoverSide {
        return switch (self) {
            .top => .bottom,
            .bottom => .top,
            .left => .right,
            .right => .left,
        };
    }
};

/// Cross-axis alignment of a popover relative to its anchor.
pub const PopoverAlign = enum {
    start,
    center,
    end,
};

/// Candidate placement specification for a `Popover`.
pub const PopoverPlacement = struct {
    side: PopoverSide = .bottom,
    align_mode: PopoverAlign = .start,
    gap: f32 = 4.0,
};

/// Payload emitted by headless widgets into `WidgetEventQueue`.
pub const WidgetEvent = struct {
    node: ui_core.UiNodeId,
    tag: []const u8 = "",
    is_final: bool = true,
    payload: Payload,

    /// Discriminated event payload.
    pub const Payload = union(enum) {
        activate: void,
        value_bool: bool,
        value_f64: f64,
        value_numeric: NumericValue,
        value_vec2: [2]f32,
        value_color: graphics.Color,
        value_index: usize,
        text_changed: void,
        text_submit: void,
        expanded: bool,
        close_requested: void,
    };
};

/// Buffered per-frame queue of widget events.
pub const WidgetEventQueue = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(WidgetEvent) = .empty,

    /// Initializes an empty event queue.
    pub fn init(allocator: std.mem.Allocator) WidgetEventQueue {
        return .{ .allocator = allocator };
    }

    /// Releases the event queue backing memory.
    pub fn deinit(self: *WidgetEventQueue) void {
        self.items.deinit(self.allocator);
    }

    /// Clears all queued events at the start of a frame or after draining.
    pub fn clear(self: *WidgetEventQueue) void {
        self.items.clearRetainingCapacity();
    }

    /// Appends a new event to the queue.
    pub fn push(self: *WidgetEventQueue, ev: WidgetEvent) !void {
        try self.items.append(self.allocator, ev);
    }
};
