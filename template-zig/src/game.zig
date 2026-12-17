const std = @import("std");

/// Player position in the 640 by 360 logical viewport.
pub const Player = struct {
    x: f32 = 312,
    y: f32 = 172,

    pub fn move(self: *Player, horizontal: f32, vertical: f32, seconds: f32) void {
        const distance = 160 * seconds / @max(1, @sqrt(horizontal * horizontal + vertical * vertical));
        self.x = std.math.clamp(self.x + horizontal * distance, 0, 624);
        self.y = std.math.clamp(self.y + vertical * distance, 28, 344);
    }
};

test "movement stays inside the viewport and preserves diagonal speed" {
    var player = Player{};
    player.move(1, 1, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 160), @sqrt((player.x - 312) * (player.x - 312) + (player.y - 172) * (player.y - 172)), 0.001);
    player.move(-1, 0, 10);
    try std.testing.expectEqual(@as(f32, 0), player.x);
}
