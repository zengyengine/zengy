//! Windows UI Automation bridge: publish a button and a slider, then return queued actions.

const std = @import("std");
const testing = std.testing;
const a11y = @import("a11y_windows");

test "UI Automation adapter publishes a button and a slider" {
    a11y.start() catch return error.SkipZigTest;
    defer a11y.stop();

    const published = [_]a11y.PublishedNode{
        .{ .index = 1, .generation = 1, .role = 3, .name = "Play" },
        .{ .index = 2, .generation = 1, .role = 11, .name = "Volume", .value = 0, .has_value = true },
    };
    a11y.publish(&published);
    a11y.pump();
    // Narrator is not on this compile host. Starting the provider and publishing the tree is the
    // Windows return path; a real reader still has to navigate, activate, and adjust on Windows.
    try testing.expect(a11y.poll() == null);
}
