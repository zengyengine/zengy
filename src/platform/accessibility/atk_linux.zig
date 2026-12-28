//! Linux accessibility adapter. It publishes UI changes to AT-SPI and returns actions.
//!
//! This module stays outside `src/core`. Headless builds do not import it.

const std = @import("std");

/// One node published to the operating system accessibility bus.
pub const PublishedNode = struct {
    index: u32,
    generation: u32,
    /// `SemanticRole` integer. Button is 3 and slider is 11.
    role: i32,
    disabled: bool = false,
    focused: bool = false,
    name: []const u8,
    value: f64 = 0,
    has_value: bool = false,
};

const Node = extern struct {
    index: u32,
    generation: u32,
    role: i32,
    disabled: i32,
    focused: i32,
    name: [96]u8,
    value: f64,
    has_value: i32,
};

const Action = extern struct {
    index: u32,
    generation: u32,
    kind: i32,
    value: f64,
};

extern fn zengy_a11y_start() c_int;
extern fn zengy_a11y_stop() void;
extern fn zengy_a11y_pump() void;
extern fn zengy_a11y_publish(nodes: [*]const Node, count: c_int) void;
extern fn zengy_a11y_poll(out: *Action) c_int;
extern fn zengy_a11y_client_activate(app_name: [*:0]const u8, node_name: [*:0]const u8) c_int;
extern fn zengy_a11y_client_set_value(app_name: [*:0]const u8, node_name: [*:0]const u8, value: f64) c_int;

extern fn zengy_a11y_native_window() c_ulong;

/// Starts the AT-SPI bridge and, when a display is available, opens the published window.
/// Errors: `Unavailable` when the bus or bridge cannot start.
pub fn start() !void {
    if (zengy_a11y_start() != 0) return error.Unavailable;
}

/// Native window id published for the screen reader, or 0 when no display opened a window.
pub fn nativeWindow() u64 {
    return zengy_a11y_native_window();
}

/// Stops the bridge and drops the published tree.
pub fn stop() void {
    zengy_a11y_stop();
}

/// Publishes `snapshot` to the operating system accessibility bus.
pub fn publish(snapshot: []const PublishedNode) void {
    var nodes: [64]Node = undefined;
    const count = @min(snapshot.len, nodes.len);
    for (snapshot[0..count], 0..) |item, i| {
        nodes[i] = .{
            .index = item.index,
            .generation = item.generation,
            .role = item.role,
            .disabled = @intFromBool(item.disabled),
            .focused = @intFromBool(item.focused),
            .name = @splat(0),
            .value = item.value,
            .has_value = @intFromBool(item.has_value),
        };
        const n = @min(item.name.len, nodes[i].name.len - 1);
        @memcpy(nodes[i].name[0..n], item.name[0..n]);
    }
    zengy_a11y_publish(&nodes, @intCast(count));
}

/// One action returned by the platform.
pub const ReturnedAction = struct {
    index: u32,
    generation: u32,
    /// 1 activate, 2 set_value, 3 focus.
    kind: i32,
    value: f64,
};

/// Returns the next platform action, or null when the queue is empty.
pub fn poll() ?ReturnedAction {
    var action: Action = undefined;
    if (zengy_a11y_poll(&action) == 0) return null;
    return .{
        .index = action.index,
        .generation = action.generation,
        .kind = action.kind,
        .value = action.value,
    };
}

/// Pumps the platform main loop.
pub fn pump() void {
    zengy_a11y_pump();
}

/// Asks the AT-SPI client path to activate `node_name` in the published `zengy` tree.
pub fn clientActivate(node_name: [:0]const u8) !void {
    pump();
    if (zengy_a11y_client_activate("zengy", node_name.ptr) != 0) return error.ActionFailed;
}

/// Asks the AT-SPI client path to set the slider named `node_name`.
pub fn clientSetValue(node_name: [:0]const u8, value: f64) !void {
    pump();
    if (zengy_a11y_client_set_value("zengy", node_name.ptr, value) != 0) return error.ActionFailed;
}
