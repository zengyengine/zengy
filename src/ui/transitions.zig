//! UI property transitions (position, scale, alpha, color) with easing and cancellation.

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core.zig");

/// Easing curve applied to transition progress `t` in `[0, 1]`.
pub const Easing = enum {
    linear,
    ease_out_cubic,
    ease_in_out_cubic,

    /// Evaluates the easing function at normalized progress `t`.
    pub fn eval(self: Easing, t_raw: f32) f32 {
        const t = std.math.clamp(t_raw, 0.0, 1.0);
        return switch (self) {
            .linear => t,
            .ease_out_cubic => 1.0 - std.math.pow(f32, 1.0 - t, 3.0),
            .ease_in_out_cubic => if (t < 0.5)
                4.0 * t * t * t
            else
                1.0 - std.math.pow(f32, -2.0 * t + 2.0, 3.0) * 0.5,
        };
    }
};

/// Clock source used to advance a `UiTransition`.
pub const TransitionClock = enum {
    realtime,
    game_time,
};

/// Active property tween attached to a `UiNodeId`.
pub const UiTransition = struct {
    node: ui_core.UiNodeId,
    duration_s: f32,
    elapsed_s: f32 = 0.0,
    delay_s: f32 = 0.0,
    repeat_count: u32 = 0,
    ping_pong: bool = false,
    clock: TransitionClock = .realtime,
    easing: Easing = .ease_out_cubic,
    from_offset_x: f32 = 0,
    to_offset_x: f32 = 0,
    from_offset_y: f32 = 0,
    to_offset_y: f32 = 0,
    from_scale: f32 = 1.0,
    to_scale: f32 = 1.0,
    from_alpha: f32 = 1.0,
    to_alpha: f32 = 1.0,
    from_color: ?graphics.Color = null,
    to_color: ?graphics.Color = null,
    active: bool = true,

    /// Current eased alpha value.
    pub fn currentAlpha(self: *const UiTransition) f32 {
        const u = self.easing.eval(self.progress());
        return self.from_alpha + (self.to_alpha - self.from_alpha) * u;
    }

    /// Current eased horizontal offset.
    pub fn currentOffsetX(self: *const UiTransition) f32 {
        const u = self.easing.eval(self.progress());
        return self.from_offset_x + (self.to_offset_x - self.from_offset_x) * u;
    }

    /// Current eased vertical offset.
    pub fn currentOffsetY(self: *const UiTransition) f32 {
        const u = self.easing.eval(self.progress());
        return self.from_offset_y + (self.to_offset_y - self.from_offset_y) * u;
    }

    /// Current eased uniform scale.
    pub fn currentScale(self: *const UiTransition) f32 {
        const u = self.easing.eval(self.progress());
        return self.from_scale + (self.to_scale - self.from_scale) * u;
    }

    /// Normalized linear progress `[0, 1]`.
    pub fn progress(self: *const UiTransition) f32 {
        if (self.duration_s <= 1e-6) return 1.0;
        return std.math.clamp(self.elapsed_s / self.duration_s, 0.0, 1.0);
    }
};

/// Manages active UI transitions, supporting cancellation and `reduced_motion`.
pub const TransitionManager = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(UiTransition) = .empty,
    reduced_motion: bool = false,

    /// Initializes a `TransitionManager`.
    pub fn init(allocator: std.mem.Allocator) TransitionManager {
        return .{ .allocator = allocator };
    }

    /// Releases transition storage.
    pub fn deinit(self: *TransitionManager) void {
        self.items.deinit(self.allocator);
    }

    /// Starts or replaces a transition on `t.node`. When `reduced_motion` is true, snaps immediately.
    pub fn start(self: *TransitionManager, t: UiTransition) !void {
        self.cancel(t.node);
        var copy = t;
        copy.active = true;
        if (self.reduced_motion or copy.duration_s <= 1e-6) {
            copy.delay_s = 0.0;
            copy.elapsed_s = copy.duration_s;
            copy.repeat_count = 0;
        }
        try self.items.append(self.allocator, copy);
    }

    /// Cancels any active transition targeting `node`.
    pub fn cancel(self: *TransitionManager, node: ui_core.UiNodeId) void {
        const target_bits: u64 = @bitCast(node);
        var i: usize = self.items.items.len;
        while (i > 0) {
            i -= 1;
            if (@as(u64, @bitCast(self.items.items[i].node)) == target_bits) {
                _ = self.items.swapRemove(i);
            }
        }
    }

    /// Advances all transitions by `dt` seconds and removes completed or dead-node entries.
    pub fn step(self: *TransitionManager, tree: *ui_core.UiTree, dt: f32) void {
        self.stepWithClocks(tree, dt, dt);
    }

    /// Advances transitions using separate `realtime_dt` and `game_dt` clocks.
    pub fn stepWithClocks(self: *TransitionManager, tree: *ui_core.UiTree, realtime_dt: f32, game_dt: f32) void {
        var i: usize = self.items.items.len;
        while (i > 0) {
            i -= 1;
            const tr = &self.items.items[i];
            const idx = tree.resolveId(tr.node) orelse {
                _ = self.items.swapRemove(i);
                continue;
            };
            var dt = @max(@as(f32, 0.0), switch (tr.clock) {
                .realtime => realtime_dt,
                .game_time => game_dt,
            });
            if (tr.delay_s > 0.0) {
                if (dt <= tr.delay_s) {
                    tr.delay_s -= dt;
                    continue;
                }
                dt -= tr.delay_s;
                tr.delay_s = 0.0;
            }
            tr.elapsed_s += dt;

            var completed = false;
            if (tr.duration_s <= 1e-6) {
                completed = true;
            } else {
                while (tr.elapsed_s >= tr.duration_s) {
                    if (tr.repeat_count > 0) {
                        tr.repeat_count -= 1;
                        tr.elapsed_s -= tr.duration_s;
                        if (tr.ping_pong) {
                            std.mem.swap(f32, &tr.from_offset_x, &tr.to_offset_x);
                            std.mem.swap(f32, &tr.from_offset_y, &tr.to_offset_y);
                            std.mem.swap(f32, &tr.from_scale, &tr.to_scale);
                            std.mem.swap(f32, &tr.from_alpha, &tr.to_alpha);
                            std.mem.swap(?graphics.Color, &tr.from_color, &tr.to_color);
                        }
                    } else {
                        tr.elapsed_s = tr.duration_s;
                        completed = true;
                        break;
                    }
                }
            }

            const node_style = &tree.nodes.items[idx].style;
            node_style.opacity = tr.currentAlpha();
            node_style.transform.translate_x = tr.currentOffsetX();
            node_style.transform.translate_y = tr.currentOffsetY();
            const sc = tr.currentScale();
            node_style.transform.scale_x = sc;
            node_style.transform.scale_y = sc;
            if (tr.to_color) |tc| {
                const fc = tr.from_color orelse tc;
                const u = tr.easing.eval(tr.progress());
                node_style.bg_color = .{
                    .r = fc.r + (tc.r - fc.r) * u,
                    .g = fc.g + (tc.g - fc.g) * u,
                    .b = fc.b + (tc.b - fc.b) * u,
                    .a = (fc.a + (tc.a - fc.a) * u) * tr.currentAlpha(),
                };
            }
            tree.markPaintDirty();
            if (completed) {
                _ = self.items.swapRemove(i);
            }
        }
    }
};

/// Damped harmonic spring state for interruptible UI motion.
pub const SpringSpec = struct {
    value: f32 = 0.0,
    target: f32 = 0.0,
    velocity: f32 = 0.0,
    stiffness: f32 = 240.0,
    damping: f32 = 22.0,

    /// Advances the spring by `dt` seconds using semi-implicit Euler integration.
    pub fn step(self: *SpringSpec, dt_raw: f32) f32 {
        if (!std.math.isFinite(dt_raw)) return self.value;
        const dt = std.math.clamp(dt_raw, 0.0, 0.05);
        const force = (self.target - self.value) * self.stiffness;
        const damp = -self.velocity * self.damping;
        self.velocity += (force + damp) * dt;
        self.value += self.velocity * dt;
        if (@abs(self.target - self.value) < 0.001 and @abs(self.velocity) < 0.001) {
            self.value = self.target;
            self.velocity = 0.0;
        }
        return self.value;
    }
};
