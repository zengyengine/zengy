//! Generational font handle registry and metric scaling helpers (`ui_core.fonts`).

const std = @import("std");

/// One font variation axis recorded on a descriptor.
pub const VariationAxis = struct {
    tag: [4]u8,
    value: f32,
};

/// Generational handle referencing a registered font descriptor.
pub const FontHandle = packed struct(u64) {
    /// Slot index inside `FontRegistry`.
    index: u32,
    /// Generation counter used to detect stale handles.
    generation: u32,
};

/// Metadata describing a logical font family and its baseline metrics.
pub const FontDescriptor = struct {
    /// Human-readable font family or asset identifier.
    name: []const u8,
    /// Baseline pixel size at `1.0` scale.
    base_px: f32 = 16.0,
    /// Default line-height multiplier relative to `base_px`.
    line_height: f32 = 1.25,
    /// Optional raw TTF/OTF font bytes for renderer registration.
    ttf_bytes: ?[]const u8 = null,
    /// Variation axes recorded with the font. Empty is the default instance.
    /// The in-tree baker stores these axes for cache identity and does not interpolate outlines.
    variation_axes: []const VariationAxis = &.{},
    /// When true and `ttf_bytes` is non-null, `FontRegistry` duplicates and owns the byte slice.
    copy_ttf_bytes: bool = false,
    /// Monotonic font identifier (0 = built-in default font; >= 1 assigned on registration).
    font_id: u64 = 0,
};

const FontEntry = struct {
    name_owned: []u8,
    base_px: f32,
    line_height: f32,
    generation: u32,
    font_id: u64,
    ttf_bytes: ?[]const u8,
    owned_bytes: ?[]u8,
    variation_axes: []const VariationAxis,
};

/// Registry mapping `FontHandle` values to `FontDescriptor` metadata.
pub const FontRegistry = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(FontEntry) = .empty,
    next_font_id: u64 = 1,

    /// Initializes an empty `FontRegistry`.
    pub fn init(allocator: std.mem.Allocator) FontRegistry {
        return .{ .allocator = allocator };
    }

    /// Releases all owned font names, owned TTF buffers, and registry storage.
    pub fn deinit(self: *FontRegistry) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.name_owned);
            if (entry.owned_bytes) |bytes| self.allocator.free(bytes);
        }
        self.entries.deinit(self.allocator);
    }

    /// Registers a font descriptor and returns its generational `FontHandle`.
    pub fn register(self: *FontRegistry, desc: FontDescriptor) !FontHandle {
        const name_owned = try self.allocator.dupe(u8, desc.name);
        errdefer self.allocator.free(name_owned);

        var owned_bytes: ?[]u8 = null;
        var ttf_bytes: ?[]const u8 = desc.ttf_bytes;
        if (desc.ttf_bytes) |bytes| {
            if (desc.copy_ttf_bytes) {
                owned_bytes = try self.allocator.dupe(u8, bytes);
                ttf_bytes = owned_bytes;
            }
        }
        errdefer if (owned_bytes) |bytes| self.allocator.free(bytes);

        const font_id: u64 = if (desc.font_id != 0) desc.font_id else blk: {
            const id = self.next_font_id;
            self.next_font_id += 1;
            break :blk id;
        };
        if (font_id >= self.next_font_id) {
            self.next_font_id = font_id + 1;
        }

        const idx: u32 = @intCast(self.entries.items.len);
        const gen: u32 = 1;
        try self.entries.append(self.allocator, .{
            .name_owned = name_owned,
            .base_px = if (desc.base_px > 0.0) desc.base_px else 16.0,
            .line_height = if (desc.line_height > 0.0) desc.line_height else 1.25,
            .generation = gen,
            .font_id = font_id,
            .ttf_bytes = ttf_bytes,
            .owned_bytes = owned_bytes,
            .variation_axes = desc.variation_axes,
        });
        return .{ .index = idx, .generation = gen };
    }

    /// Resolves `handle` to its `FontDescriptor`, or `null` if invalid or stale.
    pub fn resolve(self: *const FontRegistry, handle: FontHandle) ?FontDescriptor {
        if (handle.index >= self.entries.items.len) return null;
        const entry = self.entries.items[handle.index];
        if (entry.generation != handle.generation) return null;
        return .{
            .name = entry.name_owned,
            .base_px = entry.base_px,
            .line_height = entry.line_height,
            .ttf_bytes = entry.ttf_bytes,
            .variation_axes = entry.variation_axes,
            .copy_ttf_bytes = entry.owned_bytes != null,
            .font_id = entry.font_id,
        };
    }

    /// Resolves a font slot by raw `index` (e.g. `UiStyle.font_id`), or `null` if out of range.
    pub fn resolveByIndex(self: *const FontRegistry, index: u32) ?FontDescriptor {
        if (index >= self.entries.items.len) return null;
        const entry = self.entries.items[index];
        return .{
            .name = entry.name_owned,
            .base_px = entry.base_px,
            .line_height = entry.line_height,
            .ttf_bytes = entry.ttf_bytes,
            .variation_axes = entry.variation_axes,
            .copy_ttf_bytes = entry.owned_bytes != null,
            .font_id = entry.font_id,
        };
    }

    /// Returns the renderer `font_id` for `handle`, or `0` (built-in default) if invalid or stale.
    pub fn fontIdFor(self: *const FontRegistry, handle: FontHandle) u64 {
        const desc = self.resolve(handle) orelse return 0;
        return desc.font_id;
    }

    /// Looks up raw TTF bytes by assigned `font_id`.
    pub fn ttfBytesFor(self: *const FontRegistry, font_id: u64) ?[]const u8 {
        if (font_id == 0) return null;
        for (self.entries.items) |entry| {
            if (entry.font_id == font_id) return entry.ttf_bytes;
        }
        return null;
    }

    /// Resolves a font descriptor by assigned `font_id` (`0` = built-in default), or `null` if not found.
    pub fn resolveByFontId(self: *const FontRegistry, font_id: u64) ?FontDescriptor {
        if (font_id == 0) return null;
        for (self.entries.items) |entry| {
            if (entry.font_id == font_id) {
                return .{
                    .name = entry.name_owned,
                    .base_px = entry.base_px,
                    .line_height = entry.line_height,
                    .ttf_bytes = entry.ttf_bytes,
                    .variation_axes = entry.variation_axes,
                    .copy_ttf_bytes = entry.owned_bytes != null,
                    .font_id = entry.font_id,
                };
            }
        }
        return null;
    }

    /// Computes the scale factor for `px` relative to the font with `font_id`,
    /// falling back to `px / 16.0` when `font_id` is `0` or not found.
    pub fn scaleForFontId(self: *const FontRegistry, font_id: u64, px: f32) f32 {
        const base = if (self.resolveByFontId(font_id)) |desc| desc.base_px else 16.0;
        if (base <= 0.0 or px <= 0.0) return 1.0;
        return px / base;
    }

    /// Computes the scale factor for `font_size_px` relative to the font's `base_px`,
    /// falling back to `font_size_px / 16.0` when `handle` is not found.
    pub fn scaleFor(self: *const FontRegistry, handle: FontHandle, font_size_px: f32) f32 {
        const base = if (self.resolve(handle)) |desc| desc.base_px else 16.0;
        if (base <= 0.0 or font_size_px <= 0.0) return 1.0;
        return font_size_px / base;
    }

    /// Computes the scale factor for `font_size_px` using a raw font slot `index`,
    /// falling back to `font_size_px / 16.0` when `index` is not found.
    pub fn scaleForIndex(self: *const FontRegistry, index: u32, font_size_px: f32) f32 {
        const base = if (self.resolveByIndex(index)) |desc| desc.base_px else 16.0;
        if (base <= 0.0 or font_size_px <= 0.0) return 1.0;
        return font_size_px / base;
    }
};
