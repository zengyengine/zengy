//! UI material handles, blend modes, image-fit geometry, and generational material registry.

const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core.zig");

/// Generational handle referencing a registered UI material in `MaterialRegistry`.
pub const UiMaterialHandle = packed struct(u64) {
    /// Slot index in the registry's backing array.
    index: u32,
    /// Generation counter used to detect stale handles after destruction.
    generation: u32,
};

/// Blend mode used when compositing a UI material.
pub const UiBlendMode = enum {
    alpha,
    additive,
    premultiplied,
};

/// Image fitting mode for mapping a texture into a layout rectangle.
pub const ImageFit = enum {
    stretch,
    contain,
    cover,
    center,
};

/// Descriptor defining a UI material's blend mode, tint, and shader parameters.
pub const UiMaterialDescriptor = struct {
    /// Human-readable material name for debugging and inspection.
    name: []const u8,
    /// Compositing blend mode.
    blend: UiBlendMode = .alpha,
    /// Multiplicative RGBA tint color.
    tint: graphics.Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
    /// Custom 4-float material parameters.
    params: [4]f32 = .{ 0, 0, 0, 0 },
    /// Optional custom WGSL shader source for this material.
    wgsl_source: ?[]const u8 = null,
    /// Optional bound texture identifier (`0` = none/white).
    texture_id: u64 = 0,
    /// Monotonic revision incremented when parameters or WGSL source change.
    revision: u64 = 1,
    /// Whether this descriptor represents a valid material state.
    valid: bool = true,
};

/// Generational registry managing `UiMaterialDescriptor` instances with last-good fallback.
pub const MaterialRegistry = struct {
    const Slot = struct {
        generation: u32 = 1,
        alive: bool = false,
        name_owned: []u8 = &.{},
        wgsl_owned: ?[]u8 = null,
        descriptor: UiMaterialDescriptor,
    };

    allocator: std.mem.Allocator,
    slots: std.ArrayList(Slot) = .empty,
    free_indices: std.ArrayList(u32) = .empty,

    /// Initializes an empty `MaterialRegistry`.
    pub fn init(allocator: std.mem.Allocator) MaterialRegistry {
        return .{ .allocator = allocator };
    }

    /// Releases all owned material names, WGSL sources, and registry storage.
    pub fn deinit(self: *MaterialRegistry) void {
        for (self.slots.items) |slot| {
            if (slot.alive) {
                self.allocator.free(slot.name_owned);
                if (slot.wgsl_owned) |w| self.allocator.free(w);
            }
        }
        self.slots.deinit(self.allocator);
        self.free_indices.deinit(self.allocator);
    }

    /// Registers a new UI material and returns its generational handle.
    pub fn create(self: *MaterialRegistry, desc: UiMaterialDescriptor) !UiMaterialHandle {
        // Reserve capacity in free_indices so destroy() can never fail to record a freed slot.
        try self.free_indices.ensureTotalCapacity(self.allocator, self.slots.items.len + 1);

        const name_owned = try self.allocator.dupe(u8, desc.name);
        errdefer self.allocator.free(name_owned);

        const wgsl_owned: ?[]u8 = if (desc.wgsl_source) |src|
            try self.allocator.dupe(u8, src)
        else
            null;
        errdefer if (wgsl_owned) |w| self.allocator.free(w);

        var stored = desc;
        stored.name = name_owned;
        stored.wgsl_source = wgsl_owned;
        if (stored.revision == 0) stored.revision = 1;

        if (self.free_indices.items.len > 0) {
            const idx = self.free_indices.pop().?;
            var slot = &self.slots.items[idx];
            slot.alive = true;
            slot.name_owned = name_owned;
            slot.wgsl_owned = wgsl_owned;
            slot.descriptor = stored;
            return .{ .index = idx, .generation = slot.generation };
        }
        const idx: u32 = @intCast(self.slots.items.len);
        try self.slots.append(self.allocator, .{
            .generation = 1,
            .alive = true,
            .name_owned = name_owned,
            .wgsl_owned = wgsl_owned,
            .descriptor = stored,
        });
        return .{ .index = idx, .generation = 1 };
    }

    /// Updates material parameters when `valid` is true; preserves last-good parameters on invalid update.
    pub fn updateParams(self: *MaterialRegistry, handle: UiMaterialHandle, params: [4]f32, valid: bool) bool {
        if (!self.isValidHandle(handle)) return false;
        if (!valid) return false;
        self.slots.items[handle.index].descriptor.params = params;
        self.slots.items[handle.index].descriptor.valid = true;
        self.slots.items[handle.index].descriptor.revision += 1;
        return true;
    }

    /// Unconditionally updates material parameters and bumps the material revision.
    pub fn setParams(self: *MaterialRegistry, handle: UiMaterialHandle, params: [4]f32) bool {
        return self.updateParams(handle, params, true);
    }

    /// Replaces the custom WGSL source for a live material and bumps its revision.
    pub fn setWgsl(self: *MaterialRegistry, handle: UiMaterialHandle, wgsl_source: ?[]const u8) !bool {
        if (!self.isValidHandle(handle)) return false;
        var slot = &self.slots.items[handle.index];
        const next_wgsl: ?[]u8 = if (wgsl_source) |src|
            try self.allocator.dupe(u8, src)
        else
            null;
        if (slot.wgsl_owned) |old| self.allocator.free(old);
        slot.wgsl_owned = next_wgsl;
        slot.descriptor.wgsl_source = next_wgsl;
        slot.descriptor.revision += 1;
        return true;
    }

    /// Resolves a live `UiMaterialHandle` to its current `UiMaterialDescriptor`, or `null` if stale/invalid.
    pub fn resolve(self: *const MaterialRegistry, handle: UiMaterialHandle) ?UiMaterialDescriptor {
        if (!self.isValidHandle(handle)) return null;
        return self.slots.items[handle.index].descriptor;
    }

    /// Alias for `resolve`.
    pub fn get(self: *const MaterialRegistry, handle: UiMaterialHandle) ?UiMaterialDescriptor {
        return self.resolve(handle);
    }

    /// Destroys a registered material, invalidating existing handles via generation bump.
    pub fn destroy(self: *MaterialRegistry, handle: UiMaterialHandle) bool {
        if (!self.isValidHandle(handle)) return false;
        var slot = &self.slots.items[handle.index];
        self.allocator.free(slot.name_owned);
        if (slot.wgsl_owned) |w| self.allocator.free(w);
        slot.name_owned = &.{};
        slot.wgsl_owned = null;
        slot.alive = false;
        slot.generation +%= 1;
        if (slot.generation == 0) slot.generation = 1;
        self.free_indices.appendAssumeCapacity(handle.index);
        return true;
    }

    fn isValidHandle(self: *const MaterialRegistry, handle: UiMaterialHandle) bool {
        if (handle.index >= self.slots.items.len) return false;
        const slot = self.slots.items[handle.index];
        return slot.alive and slot.generation == handle.generation;
    }
};

/// Computes the destination rectangle for a texture of size `(tex_w, tex_h)` inside `box` using `fit`.
pub fn computeImageFitRect(box: ui_core.Rect, tex_w: f32, tex_h: f32, fit: ImageFit) ui_core.Rect {
    if (box.width <= 0 or box.height <= 0 or tex_w <= 0 or tex_h <= 0) {
        return box;
    }
    return switch (fit) {
        .stretch => box,
        .contain => blk: {
            const scale = @min(box.width / tex_w, box.height / tex_h);
            const w = tex_w * scale;
            const h = tex_h * scale;
            break :blk .{
                .x = box.x + (box.width - w) * 0.5,
                .y = box.y + (box.height - h) * 0.5,
                .width = w,
                .height = h,
            };
        },
        .cover => blk: {
            const scale = @max(box.width / tex_w, box.height / tex_h);
            const w = tex_w * scale;
            const h = tex_h * scale;
            break :blk .{
                .x = box.x + (box.width - w) * 0.5,
                .y = box.y + (box.height - h) * 0.5,
                .width = w,
                .height = h,
            };
        },
        .center => .{
            .x = box.x + (box.width - tex_w) * 0.5,
            .y = box.y + (box.height - tex_h) * 0.5,
            .width = tex_w,
            .height = tex_h,
        },
    };
}
