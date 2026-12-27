//! Converts a frame of `DrawCommand`s into textured triangles grouped into draw batches.
//!
//! Pure CPU code (no GPU types): a batch is a run of vertices that share one texture slot and one scissor
//! rectangle, so the renderer issues one draw call per batch. All coordinates are scaled from logical units
//! to physical pixels here, matching the legacy 2D contract (viewport in pixels, origin top-left).

const std = @import("std");
const graphics = @import("graphics");
const text = @import("text");
const tess = @import("tessellate.zig");

pub const Vertex = tess.Vertex2DTextured;
pub const ScissorRect = tess.ScissorRect;
pub const Quad = tess.TexturedQuad;

/// Which texture a batch samples. `user` carries the id handed out by the renderer.
pub const TextureSlot = union(enum) {
    white,
    font,
    font_id: u64,
    icons,
    user: u64,
};

pub const BatchMaterial = struct {
    id: u64 = 0,
    params: [4]f32 = .{ 0, 0, 0, 0 },
    tint: graphics.Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },

    pub fn eql(a: BatchMaterial, b: BatchMaterial) bool {
        return a.id == b.id and
            std.mem.eql(f32, &a.params, &b.params) and
            a.tint.r == b.tint.r and
            a.tint.g == b.tint.g and
            a.tint.b == b.tint.b and
            a.tint.a == b.tint.a;
    }
};

pub const Batch = struct {
    first_vertex: u32,
    vertex_count: u32,
    texture: TextureSlot,
    scissor: ?ScissorRect,
    material_id: u64 = 0,
    material_params: [4]f32 = .{ 0, 0, 0, 0 },
    material_tint: graphics.Color = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
};

/// Optional callback used by `Batcher` to resolve extra registered TTF atlases by `font_id`.
pub const FontLookup = struct {
    ctx: *const anyopaque,
    get_atlas: *const fn (ctx: *const anyopaque, font_id: u64) ?*const text.TtfAtlas,
};

/// Baked CPU atlases the batcher needs for text measurement and glyph placement.
pub const Atlases = struct {
    font: *const text.TtfAtlas,
    icons: *const text.IconAtlas,
    extra_fonts: ?FontLookup = null,

    pub fn fontFor(self: Atlases, font_id: u64) struct { atlas: *const text.TtfAtlas, slot: TextureSlot } {
        if (font_id != 0) {
            if (self.extra_fonts) |lookup| {
                if (lookup.get_atlas(lookup.ctx, font_id)) |atlas| {
                    return .{ .atlas = atlas, .slot = .{ .font_id = font_id } };
                }
            }
        }
        return .{ .atlas = self.font, .slot = .font };
    }
};

pub const Batcher = struct {
    allocator: std.mem.Allocator,
    vertices: std.ArrayList(Vertex) = .empty,
    batches: std.ArrayList(Batch) = .empty,
    text_scratch: std.ArrayList(text.TextQuad) = .empty,
    /// Active nested clips, outermost first; grows with the deepest nesting seen and keeps its capacity.
    clip_stack: std.ArrayList(ScissorRect) = .empty,

    pub fn init(allocator: std.mem.Allocator) Batcher {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Batcher) void {
        self.vertices.deinit(self.allocator);
        self.batches.deinit(self.allocator);
        self.text_scratch.deinit(self.allocator);
        self.clip_stack.deinit(self.allocator);
    }

    /// Drops the previous frame while keeping capacity, so steady-state frames do not allocate.
    pub fn reset(self: *Batcher) void {
        self.vertices.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
    }

    fn flush(self: *Batcher, slot: TextureSlot, scissor: ?ScissorRect, mat: BatchMaterial, first: u32, count: u32) !void {
        if (count == 0) return;
        if (self.batches.items.len > 0) {
            const last = &self.batches.items[self.batches.items.len - 1];
            const last_mat: BatchMaterial = .{
                .id = last.material_id,
                .params = last.material_params,
                .tint = last.material_tint,
            };
            if (std.meta.eql(last.texture, slot) and ScissorRect.eql(last.scissor, scissor) and BatchMaterial.eql(last_mat, mat)) {
                last.vertex_count += count;
                return;
            }
        }
        try self.batches.append(self.allocator, .{
            .first_vertex = first,
            .vertex_count = count,
            .texture = slot,
            .scissor = scissor,
            .material_id = mat.id,
            .material_params = mat.params,
            .material_tint = mat.tint,
        });
    }

    fn mark(self: *const Batcher) u32 {
        return @intCast(self.vertices.items.len);
    }

    fn added(self: *const Batcher, first: u32) u32 {
        return @intCast(self.vertices.items.len - first);
    }

    /// Rebuilds vertices and batches for one frame. `triangles` (three vertices each) and `queued` quads
    /// (sprites) are already in physical pixels and draw first, under the command list. The `.clear` command
    /// is the provider's business, not ours.
    pub fn build(
        self: *Batcher,
        commands: []const graphics.DrawCommand,
        queued: []const Quad,
        triangles: []const Vertex,
        dpi_scale: f32,
        atlases: Atlases,
    ) !void {
        self.reset();
        const dpi = if (dpi_scale > 0) dpi_scale else 1.0;
        self.clip_stack.clearRetainingCapacity();
        var active: ?ScissorRect = null;

        if (triangles.len >= 3) {
            const first = self.mark();
            try self.vertices.appendSlice(self.allocator, triangles[0 .. triangles.len / 3 * 3]);
            try self.flush(.white, null, .{}, first, self.added(first));
        }

        for (queued) |q| {
            const first = self.mark();
            try tess.appendTexturedQuadVertices(&self.vertices, self.allocator, q);
            const slot: TextureSlot = if (q.texture == 0) .white else .{ .user = q.texture };
            try self.flush(slot, q.scissor, .{ .id = q.material_id, .params = q.material_params, .tint = q.material_tint }, first, 6);
        }

        for (commands) |cmd| switch (cmd) {
            .clear => {},
            .clip_rect => |maybe| {
                self.clip_stack.clearRetainingCapacity();
                if (maybe) |r| {
                    const sc = toScissor(r, dpi);
                    try self.clip_stack.append(self.allocator, sc);
                    active = sc;
                } else active = null;
            },
            .clip_push => |r| {
                const sc = toScissor(r, dpi);
                const next = if (active) |prev| intersect(prev, sc) else sc;
                try self.clip_stack.append(self.allocator, next);
                active = next;
            },
            .clip_pop => {
                _ = self.clip_stack.pop();
                active = self.clip_stack.getLastOrNull();
            },
            .rect => |r| {
                const first = self.mark();
                try tess.appendTexturedQuadVertices(&self.vertices, self.allocator, .{
                    .x = r.x * dpi,
                    .y = r.y * dpi,
                    .width = r.width * dpi,
                    .height = r.height * dpi,
                    .color = r.color,
                    .scissor = active,
                });
                try self.flush(.white, active, .{ .id = r.material_id, .params = r.material_params, .tint = r.material_tint }, first, 6);
            },
            .image => |im| {
                const first = self.mark();
                try tess.appendTexturedQuadVertices(&self.vertices, self.allocator, .{
                    .x = im.x * dpi,
                    .y = im.y * dpi,
                    .width = im.width * dpi,
                    .height = im.height * dpi,
                    .u0 = im.u0,
                    .v0 = im.v0,
                    .u1 = im.u1,
                    .v1 = im.v1,
                    .color = im.tint,
                    .texture = im.texture_id,
                    .scissor = active,
                });
                const slot: TextureSlot = if (im.texture_id == 0) .white else .{ .user = im.texture_id };
                try self.flush(slot, active, .{ .id = im.material_id, .params = im.material_params, .tint = im.material_tint }, first, 6);
            },
            .mesh_2d => |m| {
                const first = self.mark();
                const tri_count = m.indices.len / 3;
                var ti: usize = 0;
                while (ti < tri_count) : (ti += 1) {
                    const idx0 = m.indices[ti * 3 + 0];
                    const idx1 = m.indices[ti * 3 + 1];
                    const idx2 = m.indices[ti * 3 + 2];
                    if (idx0 >= m.vertices.len or idx1 >= m.vertices.len or idx2 >= m.vertices.len) continue;
                    inline for (.{ idx0, idx1, idx2 }) |idx| {
                        const v = m.vertices[idx];
                        try self.vertices.append(self.allocator, .{
                            .x = v.x * dpi,
                            .y = v.y * dpi,
                            .u = v.u,
                            .v = v.v,
                            .r = v.r,
                            .g = v.g,
                            .b = v.b,
                            .a = v.a,
                        });
                    }
                }
                const slot: TextureSlot = if (m.texture_id == 0) .white else .{ .user = m.texture_id };
                try self.flush(slot, active, .{ .id = m.material_id, .params = m.material_params, .tint = m.material_tint }, first, self.added(first));
            },
            .rounded_rect => |rr| {
                const first = self.mark();
                try tess.appendRoundedRectVertices(
                    &self.vertices,
                    self.allocator,
                    rr.x * dpi,
                    rr.y * dpi,
                    rr.width * dpi,
                    rr.height * dpi,
                    rr.color,
                    rr.border_color,
                    scale4(rr.border_widths, dpi),
                    scale4(rr.corner_radii, dpi),
                    if (rr.corner_radii_y) |ry| scale4(ry, dpi) else null,
                );
                try self.flush(.white, active, .{ .id = rr.material_id, .params = rr.material_params, .tint = rr.material_tint }, first, self.added(first));
            },
            .gradient_rect => |gr| {
                const first = self.mark();
                try tess.appendGradientRectVertices(
                    &self.vertices,
                    self.allocator,
                    gr.x * dpi,
                    gr.y * dpi,
                    gr.width * dpi,
                    gr.height * dpi,
                    gr.kind,
                    gr.stops,
                    scale4(gr.corner_radii, dpi),
                    if (gr.corner_radii_y) |ry| scale4(ry, dpi) else null,
                );
                try self.flush(.white, active, .{}, first, self.added(first));
            },
            .color_wheel => |cw| {
                const first = self.mark();
                try tess.appendColorWheelVertices(&self.vertices, self.allocator, cw.x * dpi, cw.y * dpi, cw.size * dpi, cw.hue_deg, cw.ring_width * dpi);
                try self.flush(.white, active, .{}, first, self.added(first));
            },
            .icon => |ic| {
                const first = self.mark();
                if (atlases.icons.makeIconQuad(@backingInt(ic.kind), ic.x * dpi, ic.y * dpi, ic.size * dpi, ic.color)) |iq| {
                    try tess.appendTexturedQuadVertices(&self.vertices, self.allocator, .{
                        .x = iq.x,
                        .y = iq.y,
                        .width = iq.width,
                        .height = iq.height,
                        .u0 = iq.u0,
                        .v0 = iq.v0,
                        .u1 = iq.u1,
                        .v1 = iq.v1,
                        .color = iq.color,
                    });
                    try self.flush(.icons, active, .{}, first, self.added(first));
                } else {
                    // No baked glyph for this icon: fall back to the geometric vector icon.
                    try tess.appendIconVertices(&self.vertices, self.allocator, ic.x * dpi, ic.y * dpi, ic.size * dpi, ic.kind, ic.color);
                    try self.flush(.white, active, .{}, first, self.added(first));
                }
            },
            .text => |tx| {
                const font_res = atlases.fontFor(tx.font_id);
                self.text_scratch.clearRetainingCapacity();
                const target_px = (if (tx.scale > 0.0) tx.scale else 2.0) * 8.0 * dpi;
                var draw_x = tx.x * dpi;
                if (tx.box_width > 0.0 and tx.align_mode != .left) {
                    const measured = font_res.atlas.measureText(tx.content, target_px);
                    const box_px = tx.box_width * dpi;
                    switch (tx.align_mode) {
                        .center => draw_x += @max(@as(f32, 0.0), (box_px - measured.width) * 0.5),
                        .right => draw_x += @max(@as(f32, 0.0), box_px - measured.width),
                        .left => {},
                    }
                }
                try font_res.atlas.emitTextQuads(self.allocator, &self.text_scratch, draw_x, tx.y * dpi, tx.content, target_px, tx.color);
                for (self.text_scratch.items) |tq| {
                    const first = self.mark();
                    try tess.appendTexturedQuadVertices(&self.vertices, self.allocator, .{
                        .x = tq.x,
                        .y = tq.y,
                        .width = tq.width,
                        .height = tq.height,
                        .u0 = tq.u0,
                        .v0 = tq.v0,
                        .u1 = tq.u1,
                        .v1 = tq.v1,
                        .color = tq.color,
                    });
                    try self.flush(font_res.slot, active, .{}, first, 6);
                }
            },
        };
    }
};

fn scale4(v: [4]f32, s: f32) [4]f32 {
    return .{ v[0] * s, v[1] * s, v[2] * s, v[3] * s };
}

/// Largest scissor coordinate magnitude. Far outside any render target, and small enough that the size of a
/// rectangle spanning the whole range still fits `i32`.
const max_scissor_coord: f64 = (1 << 30) - 1;

const ScissorSpan = struct { start: i32, len: u32 };

/// Converts one axis of a clip rectangle to whole pixels. The start may be negative, so a clip that begins
/// outside the target keeps its far edge. Huge and infinite values saturate; NaN counts as zero.
fn scissorSpan(start: f32, len: f32) ScissorSpan {
    // Twice as wide as the start range, so an infinite length always reaches the far limit.
    const finite_limit: f64 = 1 << 40;
    const from = if (std.math.isNan(start)) 0.0 else @floor(std.math.clamp(@as(f64, start), -finite_limit, finite_limit));
    const size = if (std.math.isNan(len)) 0.0 else @floor(std.math.clamp(@as(f64, len), 0.0, 2.0 * finite_limit));
    const lo = std.math.clamp(from, -max_scissor_coord, max_scissor_coord);
    const hi = std.math.clamp(from + size, -max_scissor_coord, max_scissor_coord);
    return .{ .start = @intFromFloat(lo), .len = @intFromFloat(hi - lo) };
}

fn toScissor(r: graphics.ClipRect, dpi: f32) ScissorRect {
    const h = scissorSpan(r.x * dpi, r.width * dpi);
    const v = scissorSpan(r.y * dpi, r.height * dpi);
    return .{ .x = h.start, .y = v.start, .w = h.len, .h = v.len };
}

fn intersect(a: ScissorRect, b: ScissorRect) ScissorRect {
    const ix0 = @max(a.x, b.x);
    const iy0 = @max(a.y, b.y);
    const ix1 = @max(@as(i64, ix0), @min(@as(i64, a.x) + a.w, @as(i64, b.x) + b.w));
    const iy1 = @max(@as(i64, iy0), @min(@as(i64, a.y) + a.h, @as(i64, b.y) + b.h));
    return .{ .x = ix0, .y = iy0, .w = @intCast(ix1 - ix0), .h = @intCast(iy1 - iy0) };
}

/// Clamps a scissor to the render target. Returns null when nothing remains visible.
pub fn clampScissor(sc: ScissorRect, width: u32, height: u32) ?ScissorRect {
    const x0 = std.math.clamp(@as(i64, sc.x), 0, @as(i64, width));
    const y0 = std.math.clamp(@as(i64, sc.y), 0, @as(i64, height));
    const x1 = std.math.clamp(@as(i64, sc.x) + sc.w, 0, @as(i64, width));
    const y1 = std.math.clamp(@as(i64, sc.y) + sc.h, 0, @as(i64, height));
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0) };
}

const testing = std.testing;

fn testAtlases(font: *text.TtfAtlas, icons: *text.IconAtlas) !Atlases {
    font.* = try text.TtfAtlas.bake(testing.allocator, text.FIRA_SANS_REGULAR, 28.0);
    icons.* = try text.IconAtlas.bake(testing.allocator, 32.0);
    return .{ .font = font, .icons = icons };
}

test "adjacent rects share one batch and clip changes split it" {
    var font: text.TtfAtlas = undefined;
    var icons: text.IconAtlas = undefined;
    const atlases = try testAtlases(&font, &icons);
    defer font.deinit();
    defer icons.deinit();
    var b = Batcher.init(testing.allocator);
    defer b.deinit();

    const red: graphics.Color = .{ .r = 1, .g = 0, .b = 0 };
    try b.build(&.{
        .{ .rect = .{ .x = 0, .y = 0, .width = 10, .height = 10, .color = red } },
        .{ .rect = .{ .x = 10, .y = 0, .width = 10, .height = 10, .color = red } },
        .{ .clip_push = .{ .x = 5, .y = 5, .width = 20, .height = 20 } },
        .{ .rect = .{ .x = 0, .y = 0, .width = 10, .height = 10, .color = red } },
        .clip_pop,
        .{ .rect = .{ .x = 0, .y = 0, .width = 10, .height = 10, .color = red } },
    }, &.{}, &.{}, 1.0, atlases);

    try testing.expectEqual(@as(usize, 24), b.vertices.items.len);
    try testing.expectEqual(@as(usize, 3), b.batches.items.len);
    try testing.expectEqual(@as(u32, 12), b.batches.items[0].vertex_count);
    try testing.expect(b.batches.items[0].scissor == null);
    try testing.expectEqual(@as(i32, 5), b.batches.items[1].scissor.?.x);
    try testing.expect(b.batches.items[2].scissor == null);
}

test "nested clips intersect and dpi scales coordinates" {
    var font: text.TtfAtlas = undefined;
    var icons: text.IconAtlas = undefined;
    const atlases = try testAtlases(&font, &icons);
    defer font.deinit();
    defer icons.deinit();
    var b = Batcher.init(testing.allocator);
    defer b.deinit();

    const c: graphics.Color = .{ .r = 1, .g = 1, .b = 1 };
    try b.build(&.{
        .{ .clip_push = .{ .x = 0, .y = 0, .width = 50, .height = 50 } },
        .{ .clip_push = .{ .x = 25, .y = 25, .width = 50, .height = 50 } },
        .{ .rect = .{ .x = 1, .y = 2, .width = 3, .height = 4, .color = c } },
    }, &.{}, &.{}, 2.0, atlases);

    const sc = b.batches.items[0].scissor.?;
    try testing.expectEqual(@as(i32, 50), sc.x);
    try testing.expectEqual(@as(u32, 50), sc.w); // (0..100) ∩ (50..150) at 2x
    try testing.expectEqual(@as(f32, 2.0), b.vertices.items[0].x);
    try testing.expectEqual(@as(f32, 4.0), b.vertices.items[0].y);
}

test "text and icons go to their atlas slots, queued quads use user textures" {
    var font: text.TtfAtlas = undefined;
    var icons: text.IconAtlas = undefined;
    const atlases = try testAtlases(&font, &icons);
    defer font.deinit();
    defer icons.deinit();
    var b = Batcher.init(testing.allocator);
    defer b.deinit();

    const white: graphics.Color = .{ .r = 1, .g = 1, .b = 1 };
    try b.build(&.{
        .{ .text = .{ .x = 0, .y = 0, .content = "Hi", .color = white } },
        .{ .icon = .{ .x = 0, .y = 0, .size = 16, .kind = .check, .color = white } },
    }, &.{.{ .x = 0, .y = 0, .width = 4, .height = 4, .texture = 42 }}, &.{}, 1.0, atlases);

    try testing.expect(b.batches.items.len >= 3);
    try testing.expectEqual(TextureSlot{ .user = 42 }, b.batches.items[0].texture);
    try testing.expectEqual(TextureSlot.font, b.batches.items[1].texture);
    try testing.expectEqual(TextureSlot.icons, b.batches.items[b.batches.items.len - 1].texture);
}

test "scissor clamping rejects empty and out-of-bounds regions" {
    try testing.expect(clampScissor(.{ .x = 200, .y = 0, .w = 10, .h = 10 }, 100, 100) == null);
    const r = clampScissor(.{ .x = -5, .y = -5, .w = 20, .h = 20 }, 100, 100).?;
    try testing.expectEqual(@as(i32, 0), r.x);
    try testing.expectEqual(@as(u32, 15), r.w);
}

test "clips nested past the initial stack capacity restore every level on pop" {
    var font: text.TtfAtlas = undefined;
    var icons: text.IconAtlas = undefined;
    const atlases = try testAtlases(&font, &icons);
    defer font.deinit();
    defer icons.deinit();
    var b = Batcher.init(testing.allocator);
    defer b.deinit();

    // Level `i` clips to x >= i. After the innermost rect, each pop must expose exactly the enclosing clip.
    const depth = 40;
    const dot: graphics.DrawCommand = .{ .rect = .{ .x = 0, .y = 0, .width = 100, .height = 10, .color = .{ .r = 1, .g = 1, .b = 1 } } };
    var commands: [3 * depth + 1]graphics.DrawCommand = undefined;
    for (0..depth) |i| {
        commands[i] = .{ .clip_push = .{ .x = @floatFromInt(i), .y = 0, .width = 100, .height = 10 } };
        commands[depth + 2 * i] = dot;
        commands[depth + 2 * i + 1] = .clip_pop;
    }
    commands[3 * depth] = dot;

    for (0..2) |_| {
        try b.build(&commands, &.{}, &.{}, 1.0, atlases);
        try testing.expectEqual(@as(usize, depth + 1), b.batches.items.len);
        for (b.batches.items[0..depth], 0..) |batch, popped| {
            try testing.expectEqual(@as(i32, @intCast(depth - 1 - popped)), batch.scissor.?.x);
        }
        try testing.expect(b.batches.items[depth].scissor == null);
    }
}

test "scissor conversion keeps the far edge of negative clips and survives huge, infinite and NaN values" {
    const inf = std.math.inf(f32);
    const nan = std.math.nan(f32);
    // A clip that starts left of and above the target keeps its right and bottom edges.
    const partial = clampScissor(toScissor(.{ .x = -10, .y = -20, .width = 50, .height = 60 }, 1.0), 100, 100).?;
    try testing.expectEqual(ScissorRect{ .x = 0, .y = 0, .w = 40, .h = 40 }, partial);

    const full = ScissorRect{ .x = 0, .y = 0, .w = 100, .h = 100 };
    for ([_]graphics.ClipRect{
        .{ .x = -1e10, .y = -1e10, .width = 1e11, .height = 1e11 },
        .{ .x = 0, .y = 0, .width = 1e10, .height = inf },
        .{ .x = -inf, .y = -3e38, .width = inf, .height = 3.4e38 },
        .{ .x = nan, .y = nan, .width = inf, .height = 1e30 },
    }) |clip| {
        const sc = toScissor(clip, 2.0);
        try testing.expectEqual(full, clampScissor(sc, 100, 100).?);
        try testing.expectEqual(full, clampScissor(intersect(sc, sc), 100, 100).?);
        try testing.expectEqual(ScissorRect{ .x = 5, .y = 5, .w = 10, .h = 10 }, intersect(sc, .{ .x = 5, .y = 5, .w = 10, .h = 10 }));
    }
    // Clips far outside the target and clips without a usable size hide everything.
    for ([_]graphics.ClipRect{
        .{ .x = 1e10, .y = 0, .width = 1e10, .height = 10 },
        .{ .x = inf, .y = 0, .width = inf, .height = 10 },
        .{ .x = 0, .y = 0, .width = nan, .height = 10 },
        .{ .x = 0, .y = 0, .width = -5, .height = 10 },
    }) |clip| try testing.expect(clampScissor(toScissor(clip, 1.0), 100, 100) == null);

    // Quads carry caller-built scissors, whose edges may not fit `i32`.
    const max = ScissorRect{ .x = std.math.maxInt(i32) - 1, .y = 0, .w = std.math.maxInt(u32), .h = std.math.maxInt(u32) };
    try testing.expect(clampScissor(max, 100, 100) == null);
    try testing.expectEqual(@as(i32, std.math.maxInt(i32) - 1), intersect(max, max).x);
}

test "queued triangles draw first as a white batch" {
    var font: text.TtfAtlas = undefined;
    var icons: text.IconAtlas = undefined;
    const atlases = try testAtlases(&font, &icons);
    defer font.deinit();
    defer icons.deinit();
    var b = Batcher.init(testing.allocator);
    defer b.deinit();

    const v = Vertex{ .x = 0, .y = 0, .u = 0, .v = 0, .r = 1, .g = 0, .b = 0, .a = 1 };
    try b.build(&.{.{ .rect = .{ .x = 0, .y = 0, .width = 4, .height = 4, .color = .{ .r = 1, .g = 1, .b = 1 } } }}, &.{}, &.{ v, v, v, v }, 1.0, atlases);
    // The stray 4th vertex is dropped: only whole triangles are accepted.
    try testing.expectEqual(@as(usize, 9), b.vertices.items.len);
    try testing.expectEqual(@as(u32, 9), b.batches.items[0].vertex_count); // white triangle + white rect merge
}

test "mesh_2d expands indexed triangles with dpi scaling and material batching" {
    var font: text.TtfAtlas = undefined;
    var icons: text.IconAtlas = undefined;
    const atlases = try testAtlases(&font, &icons);
    defer font.deinit();
    defer icons.deinit();
    var b = Batcher.init(testing.allocator);
    defer b.deinit();

    const verts = [_]graphics.MeshVertex2D{
        .{ .x = 0, .y = 0, .u = 0, .v = 0, .r = 1, .g = 0, .b = 0, .a = 1 },
        .{ .x = 10, .y = 0, .u = 1, .v = 0, .r = 0, .g = 1, .b = 0, .a = 1 },
        .{ .x = 10, .y = 10, .u = 1, .v = 1, .r = 0, .g = 0, .b = 1, .a = 1 },
        .{ .x = 0, .y = 10, .u = 0, .v = 1, .r = 1, .g = 1, .b = 1, .a = 1 },
    };
    const indices = [_]u32{ 0, 1, 2, 0, 2, 3 };

    try b.build(&.{
        .{ .mesh_2d = .{
            .vertices = &verts,
            .indices = &indices,
            .texture_id = 99,
            .material_id = 7,
            .material_params = .{ 0.5, 1.0, 0.0, 0.0 },
            .material_tint = .{ .r = 0.8, .g = 0.9, .b = 1.0, .a = 1.0 },
        } },
        .{ .rect = .{ .x = 0, .y = 0, .width = 5, .height = 5, .color = .{ .r = 1, .g = 1, .b = 1 }, .material_id = 7, .material_params = .{ 0.5, 1.0, 0.0, 0.0 } } },
        .{ .rect = .{ .x = 5, .y = 0, .width = 5, .height = 5, .color = .{ .r = 1, .g = 1, .b = 1 } } },
    }, &.{}, &.{}, 2.0, atlases);

    try testing.expectEqual(@as(usize, 18), b.vertices.items.len);
    try testing.expectEqual(@as(usize, 3), b.batches.items.len);
    try testing.expectEqual(TextureSlot{ .user = 99 }, b.batches.items[0].texture);
    try testing.expectEqual(@as(u64, 7), b.batches.items[0].material_id);
    try testing.expectApproxEqAbs(@as(f32, 0.5), b.batches.items[0].material_params[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 20.0), b.vertices.items[1].x, 1e-6);
    try testing.expectEqual(@as(u64, 7), b.batches.items[1].material_id);
    try testing.expectEqual(@as(u64, 0), b.batches.items[2].material_id);
}

test "text font_id selects extra registered font atlas when present" {
    var font: text.TtfAtlas = undefined;
    var icons: text.IconAtlas = undefined;
    var atlases = try testAtlases(&font, &icons);
    defer font.deinit();
    defer icons.deinit();

    var extra = try text.TtfAtlas.bake(testing.allocator, text.FIRA_SANS_REGULAR, 24.0);
    defer extra.deinit();

    const Lookup = struct {
        fn get(ctx: *const anyopaque, id: u64) ?*const text.TtfAtlas {
            const ptr: *const text.TtfAtlas = @ptrCast(@alignCast(ctx));
            return if (id == 42) ptr else null;
        }
    };
    atlases.extra_fonts = .{ .ctx = &extra, .get_atlas = Lookup.get };

    var b = Batcher.init(testing.allocator);
    defer b.deinit();
    const white: graphics.Color = .{ .r = 1, .g = 1, .b = 1 };
    try b.build(&.{
        .{ .text = .{ .x = 0, .y = 0, .content = "A", .color = white, .font_id = 0 } },
        .{ .text = .{ .x = 0, .y = 20, .content = "B", .color = white, .font_id = 42 } },
        .{ .text = .{ .x = 0, .y = 40, .content = "C", .color = white, .font_id = 999 } },
    }, &.{}, &.{}, 1.0, atlases);

    try testing.expectEqual(@as(usize, 3), b.batches.items.len);
    try testing.expectEqual(TextureSlot.font, b.batches.items[0].texture);
    try testing.expectEqual(TextureSlot{ .font_id = 42 }, b.batches.items[1].texture);
    try testing.expectEqual(TextureSlot.font, b.batches.items[2].texture);
}
