//! Retained labels for the three-slot inventory overlay.
const std = @import("std");
const ui = @import("ui_core");

const keys = [_][]const u8{ "seed.0", "seed.1", "seed.2" };

pub const Hotbar = struct {
    bindings: ui.binding.BindingStore,
    labels: [3][48]u8 = undefined,

    pub fn init(allocator: std.mem.Allocator) Hotbar {
        return .{ .bindings = ui.binding.BindingStore.init(allocator) };
    }

    pub fn deinit(self: *Hotbar) void {
        self.bindings.deinit();
    }

    pub fn refresh(self: *Hotbar, seeds: [3]u8) !void {
        for (keys, seeds, 0..) |key, count, index| {
            if (try self.bindings.set(key, .{ .int_ = count })) {
                _ = try std.fmt.bufPrintSentinel(&self.labels[index], "Slot {d}: {d}", .{ index + 1, count }, 0);
            }
        }
    }
};

test "planting changes only the bound slot" {
    var bar = Hotbar.init(std.testing.allocator);
    defer bar.deinit();
    try bar.refresh(.{ 9, 6, 3 });
    try bar.refresh(.{ 9, 5, 3 });
    try std.testing.expectEqual(@as(u64, 1), bar.bindings.revision(keys[0]));
    try std.testing.expectEqual(@as(u64, 2), bar.bindings.revision(keys[1]));
    try std.testing.expectEqual(@as(u64, 1), bar.bindings.revision(keys[2]));
    try std.testing.expectEqualStrings("Slot 2: 5", std.mem.sliceTo(&bar.labels[1], 0));
}
