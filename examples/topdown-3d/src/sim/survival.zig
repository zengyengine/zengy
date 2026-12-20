//! Headless survival stats and in-game day/night clock module (`src/sim/survival.zig`).
//!
//! Keeps hunger, thirst, bleeding, and world time decoupled from rendering so tests and
//! headless servers can simulate hours of survival in milliseconds.

const std = @import("std");
const engine = @import("engine");

/// ECS component attached to the survivor entity tracking vital needs and status effects.
pub const SurvivalStats = struct {
    hunger: f32 = 100.0,
    thirst: f32 = 100.0,
    bleeding: bool = false,
    bleed_accum: f32 = 0.0,
    starve_accum: f32 = 0.0,
};

/// Engine resource tracking accelerated in-game day/night time.
pub const WorldClock = struct {
    day: u32 = 1,
    hour_of_day: f32 = 9.5,
    hours_per_minute: f32 = 3.0,

    pub fn advance(self: *WorldClock, dt_seconds: f32) void {
        self.hour_of_day += (dt_seconds / 60.0) * self.hours_per_minute;
        while (self.hour_of_day >= 24.0) {
            self.hour_of_day -= 24.0;
            self.day += 1;
        }
    }

    /// Computes a sky RGB tint smoothly transitioning across dawn, daylight, dusk, and night.
    pub fn skyColor(self: WorldClock) [3]f32 {
        // Peak brightness around 13:00, darkest around 01:00.
        const angle = ((self.hour_of_day - 6.0) / 24.0) * std.math.pi * 2.0;
        const daylight = std.math.clamp(0.5 + 0.5 * @sin(angle), 0.0, 1.0);
        return .{
            0.02 + daylight * 0.14,
            0.03 + daylight * 0.21,
            0.07 + daylight * 0.30,
        };
    }
};

/// Advances the world clock and drains survivor hunger/thirst; applies periodic bleed damage.
pub fn stepSurvival(clock: *WorldClock, stats: *SurvivalStats, hp: *i32, dt: f32) void {
    clock.advance(dt);
    stats.hunger = @max(0.0, stats.hunger - dt * 0.55);
    stats.thirst = @max(0.0, stats.thirst - dt * 0.85);

    if (stats.bleeding) {
        stats.bleed_accum += dt;
        if (stats.bleed_accum >= 2.5) {
            stats.bleed_accum -= 2.5;
            hp.* = @max(0, hp.* - 2);
        }
    } else {
        stats.bleed_accum = 0.0;
    }

    if (stats.hunger <= 0.0 or stats.thirst <= 0.0) {
        stats.starve_accum += dt;
        if (stats.starve_accum >= 3.0) {
            stats.starve_accum -= 3.0;
            hp.* = @max(0, hp.* - 1);
        }
    } else {
        stats.starve_accum = 0.0;
    }
}

/// Optional `engine.Module` registering `WorldClock` and `SurvivalStats` for standalone composition.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "game.survival",
            .version = "0.1.0",
            .provides_capabilities = &.{"game.survival/1"},
        },
        .build = struct {
            fn build(raw_app: *anyopaque) !void {
                const app: *engine.App = @ptrCast(@alignCast(raw_app));
                if (!app.resources.contains(WorldClock)) {
                    try app.resources.insert(WorldClock, .{});
                }
                _ = try app.registerComponent(SurvivalStats);
            }
        }.build,
    };
}

test "world clock wraps days and survival drains hunger, thirst, and bleeding HP" {
    var clock = WorldClock{ .day = 1, .hour_of_day = 23.5, .hours_per_minute = 60.0 };
    var stats = SurvivalStats{ .hunger = 50.0, .thirst = 50.0, .bleeding = true };
    var hp: i32 = 100;

    // 3.0 seconds with 60 hours/minute advances 3 hours -> wraps to Day 2 at 02:30 and triggers 1 bleed tick.
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        stepSurvival(&clock, &stats, &hp, 0.1);
    }

    try std.testing.expectEqual(@as(u32, 2), clock.day);
    try std.testing.expect(clock.hour_of_day < 3.0);
    try std.testing.expect(stats.hunger < 50.0);
    try std.testing.expect(stats.thirst < 50.0);
    try std.testing.expectEqual(@as(i32, 98), hp);
}
