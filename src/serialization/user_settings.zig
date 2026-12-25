//! Typed user settings: window, audio and layout preferences, stored as versioned JSON.
//!
//! `persistence.Store.saveSettings` stores opaque bytes with a checksum. This module defines what those bytes mean:
//! `encode` writes the current version, `decode` refuses unknown versions, ignores fields it does not know, and clamps
//! every value into its range, so a hand-edited or partly written file cannot put the app in an invalid state.
//!
//! Typical use: `store.saveSettings(io, try user_settings.encode(allocator, settings))` and, on start,
//! `if (try store.loadSettings(io)) |bytes| { defer allocator.free(bytes); settings = try user_settings.decode(allocator, bytes); }`.

const std = @import("std");

/// Format version written by `encode`. `decode` accepts this version only.
pub const CURRENT_VERSION: u32 = 1;

pub const WindowSettings = struct {
    width: u32 = 1280,
    height: u32 = 720,
    fullscreen: bool = false,
    vsync: bool = true,
};

pub const AudioSettings = struct {
    /// Linear gains in `[0, 1]`.
    master: f32 = 1.0,
    music: f32 = 1.0,
    effects: f32 = 1.0,
};

pub const LayoutSettings = struct {
    /// Width of side panels in logical pixels.
    sidebar_width: f32 = 280,
    /// Fraction of the split taken by the first pane, in `[0.05, 0.95]`.
    panel_split: f32 = 0.5,
};

pub const UserSettings = struct {
    version: u32 = CURRENT_VERSION,
    window: WindowSettings = .{},
    audio: AudioSettings = .{},
    layout: LayoutSettings = .{},

    /// Clamps every value into its documented range. Non-finite floats return to their defaults.
    pub fn sanitize(self: *UserSettings) void {
        self.version = CURRENT_VERSION;
        self.window.width = std.math.clamp(self.window.width, MIN_WINDOW_DIM, MAX_WINDOW_DIM);
        self.window.height = std.math.clamp(self.window.height, MIN_WINDOW_DIM, MAX_WINDOW_DIM);
        self.audio.master = unitOr(self.audio.master, 1.0);
        self.audio.music = unitOr(self.audio.music, 1.0);
        self.audio.effects = unitOr(self.audio.effects, 1.0);
        self.layout.sidebar_width = if (std.math.isFinite(self.layout.sidebar_width))
            std.math.clamp(self.layout.sidebar_width, 0, MAX_SIDEBAR_WIDTH)
        else
            @as(f32, 280);
        self.layout.panel_split = if (std.math.isFinite(self.layout.panel_split))
            std.math.clamp(self.layout.panel_split, 0.05, 0.95)
        else
            @as(f32, 0.5);
    }
};

pub const MIN_WINDOW_DIM: u32 = 320;
pub const MAX_WINDOW_DIM: u32 = 16384;
pub const MAX_SIDEBAR_WIDTH: f32 = 4096;

fn unitOr(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, 0, 1) else fallback;
}

/// Serialises `settings` as JSON with the current version. The caller frees the result with `allocator`.
pub fn encode(allocator: std.mem.Allocator, settings: UserSettings) ![]u8 {
    var copy = settings;
    copy.sanitize();
    return std.json.Stringify.valueAlloc(allocator, copy, .{});
}

/// Parses and validates settings. Unknown versions fail with `UnsupportedVersion`, so an older build does not
/// silently misread a newer file. Unknown fields are ignored, and out-of-range values are clamped.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !UserSettings {
    const parsed = try std.json.parseFromSlice(UserSettings, allocator, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value.version != CURRENT_VERSION) return error.UnsupportedVersion;
    var settings = parsed.value;
    settings.sanitize();
    return settings;
}

test "default settings round-trip through encode and decode" {
    const a = std.testing.allocator;
    const bytes = try encode(a, .{});
    defer a.free(bytes);
    const back = try decode(a, bytes);
    try std.testing.expectEqual(CURRENT_VERSION, back.version);
    try std.testing.expectEqual(@as(u32, 1280), back.window.width);
    try std.testing.expectEqual(true, back.window.vsync);
    try std.testing.expectEqual(@as(f32, 0.5), back.layout.panel_split);
}

test "custom values survive a round trip" {
    const a = std.testing.allocator;
    const bytes = try encode(a, .{
        .window = .{ .width = 1920, .height = 1080, .fullscreen = true, .vsync = false },
        .audio = .{ .master = 0.25, .music = 0.5, .effects = 0.75 },
        .layout = .{ .sidebar_width = 333, .panel_split = 0.3 },
    });
    defer a.free(bytes);
    const back = try decode(a, bytes);
    try std.testing.expectEqual(@as(u32, 1920), back.window.width);
    try std.testing.expect(back.window.fullscreen);
    try std.testing.expect(!back.window.vsync);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), back.audio.master, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 333), back.layout.sidebar_width, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), back.layout.panel_split, 1e-6);
}

test "out-of-range values are clamped on encode and on decode" {
    const a = std.testing.allocator;
    const bytes = try encode(a, .{
        .window = .{ .width = 10, .height = 99999 },
        .audio = .{ .master = 3.0, .music = -1.0, .effects = std.math.inf(f32) },
        .layout = .{ .sidebar_width = -5, .panel_split = 2.0 },
    });
    defer a.free(bytes);
    const back = try decode(a, bytes);
    try std.testing.expectEqual(MIN_WINDOW_DIM, back.window.width);
    try std.testing.expectEqual(MAX_WINDOW_DIM, back.window.height);
    try std.testing.expectEqual(@as(f32, 1.0), back.audio.master);
    try std.testing.expectEqual(@as(f32, 0.0), back.audio.music);
    try std.testing.expectEqual(@as(f32, 1.0), back.audio.effects);
    try std.testing.expectEqual(@as(f32, 0.0), back.layout.sidebar_width);
    try std.testing.expectEqual(@as(f32, 0.95), back.layout.panel_split);

    // The same clamping applies to a hand-edited file.
    const edited = try decode(a, "{\"version\":1,\"audio\":{\"master\":7,\"music\":1,\"effects\":1},\"window\":{\"width\":1,\"height\":600}}");
    try std.testing.expectEqual(@as(f32, 1.0), edited.audio.master);
    try std.testing.expectEqual(MIN_WINDOW_DIM, edited.window.width);
}

test "unsupported versions are refused and unknown fields are ignored" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedVersion, decode(a, "{\"version\":2,\"window\":{}}"));
    try std.testing.expectError(error.UnsupportedVersion, decode(a, "{\"version\":0}"));

    // Fields from a newer minor revision do not stop the current build from reading the file.
    const future = try decode(a, "{\"version\":1,\"telemetry\":{\"opt_in\":true},\"window\":{\"width\":800,\"height\":600,\"dpi\":2}}");
    try std.testing.expectEqual(@as(u32, 800), future.window.width);
}

test "malformed JSON is an error, not a default" {
    const a = std.testing.allocator;
    try std.testing.expect(std.meta.isError(decode(a, "{\"version\":1,")));
    try std.testing.expect(std.meta.isError(decode(a, "not json")));
}
