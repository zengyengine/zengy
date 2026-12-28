//! Unit Tests for `src/renderer/text` (`src/renderer/text/tests/text_tests.zig`).

const std = @import("std");
const testing = std.testing;
const text = @import("text");

test "generateFontAtlasRgba8 produces expected dimensions and non-empty glyphs" {
    const pixels = try text.generateFontAtlasRgba8(testing.allocator);
    defer testing.allocator.free(pixels);

    try testing.expectEqual(@as(usize, text.ATLAS_WIDTH * text.ATLAS_HEIGHT * 4), pixels.len);

    var lit_pixels: usize = 0;
    var i: usize = 3;
    while (i < pixels.len) : (i += 4) {
        if (pixels[i] == 255) lit_pixels += 1;
    }
    try testing.expect(lit_pixels > 500);
}

test "measureText and emitTextQuads handle spaces and newlines" {
    const size = text.measureText("AB\nC", 2.0);
    try testing.expectEqual(@as(f32, 32.0), size.width);
    // 2 lines of 16 px glyphs plus one 4 px leading gap: the same pitch emitTextQuads uses.
    try testing.expectEqual(@as(f32, 36.0), size.height);

    var quads: std.ArrayList(text.TextQuad) = .empty;
    defer quads.deinit(testing.allocator);

    try text.emitTextQuads(testing.allocator, &quads, 10.0, 20.0, "A B", 2.0, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
    // Space is skipped, so only 'A' and 'B' emit quads.
    try testing.expectEqual(@as(usize, 2), quads.items.len);
    try testing.expectEqual(@as(f32, 10.0), quads.items[0].x);
    try testing.expectEqual(@as(f32, 42.0), quads.items[1].x);
}

test "UTF-8 text measures and draws one glyph per code point, matching line pitch" {
    // "añ€😀" is 4 code points (1+2+3+4 bytes): width must be 4 glyphs, not 10.
    const size = text.measureText("añ€😀", 1.0);
    try testing.expectEqual(@as(f32, 4 * 8.0), size.width);

    var quads: std.ArrayList(text.TextQuad) = .empty;
    defer quads.deinit(testing.allocator);
    try text.emitTextQuads(testing.allocator, &quads, 0, 0, "añ€😀", 1.0, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
    try testing.expectEqual(@as(usize, 4), quads.items.len);
    try testing.expectEqual(@as(f32, 24.0), quads.items[3].x);

    // Malformed bytes never loop or panic; each becomes one replacement glyph.
    const bad = text.measureText("a\xff\xc3", 1.0);
    try testing.expectEqual(@as(f32, 3 * 8.0), bad.width);

    // Measured block height equals the distance the last baseline moves when drawn.
    const two = text.measureText("a\nb", 1.0);
    quads.clearRetainingCapacity();
    try text.emitTextQuads(testing.allocator, &quads, 0, 0, "a\nb", 1.0, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
    try testing.expectEqual(two.height, quads.items[1].y + 8.0);
    try testing.expectEqual(text.lineAdvance(1.0), quads.items[1].y - quads.items[0].y);
}

test "TtfAtlas bakes Latin, Greek, and Cyrillic glyphs and falls back to '?' for the rest" {
    var atlas = try text.TtfAtlas.bake(testing.allocator, text.FIRA_SANS_REGULAR, 28.0);
    defer atlas.deinit();
    try testing.expectEqual(@as(u32, 1024), atlas.width);

    // Extended glyphs exist, have real size and advance, and live in their own atlas cells.
    for ([_]u21{ 'é', 'ñ', 'Ž', 'ß', '€', 'Ж', 'я', 'Ω', 'λ', '—' }) |cp| {
        const g = atlas.glyph(cp);
        try testing.expect(g.xadvance > 0);
        try testing.expect(g.x1 > g.x0 and g.y1 > g.y0);
        try testing.expect(g != atlas.glyph('?'));
    }
    // 'é' and 'e' are different glyphs, and Cyrillic 'Ж' is wider than 'i'.
    try testing.expect(atlas.glyph('é') != atlas.glyph('e'));
    try testing.expect(atlas.glyph('Ж').xadvance > atlas.glyph('i').xadvance);
    // Not baked (CJK, emoji) -> the visible '?' glyph, never a blank or garbage.
    try testing.expect(atlas.glyph(0x4E2D) == atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x1F600) == atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x0627) == atlas.glyph('?')); // Fira Sans has no Arabic glyphs.
    try testing.expect(atlas.glyph(0x7F) == atlas.glyph('?'));

    // Extended cells never overlap ASCII cells and lie inside the texture.
    var ascii_bottom: u16 = 0;
    for (atlas.chars) |c| ascii_bottom = @max(ascii_bottom, c.y1);
    for (atlas.extra) |c| {
        if (c.xadvance < 0) continue;
        try testing.expect(c.y0 > ascii_bottom);
        try testing.expect(c.x1 <= atlas.width and c.y1 <= atlas.height);
    }

    // Measure and draw agree, one glyph per code point, extended text included.
    const size = atlas.measureText("café Жλ€", 28.0);
    var quads: std.ArrayList(text.TextQuad) = .empty;
    defer quads.deinit(testing.allocator);
    try atlas.emitTextQuads(testing.allocator, &quads, 0, 0, "café Жλ€", 28.0, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
    try testing.expectEqual(@as(usize, 7), quads.items.len); // the space draws nothing
    try testing.expect(size.width > 8 * 5);
    const last = quads.items[quads.items.len - 1];
    try testing.expect(last.x < size.width);
    // Baked pixels for 'é' really contain ink (the alpha plane is not empty at its cell).
    const g = atlas.glyph('é');
    var ink: usize = 0;
    var yy: usize = g.y0;
    while (yy < g.y1) : (yy += 1) {
        var xx: usize = g.x0;
        while (xx < g.x1) : (xx += 1) {
            if (atlas.rgba_pixels[(yy * atlas.width + xx) * 4 + 3] > 0) ink += 1;
        }
    }
    try testing.expect(ink > 20);
}

test "bitmap layout is shared by measure, cursor, and selection" {
    var layout = try text.layoutText(testing.allocator, "ab\ncd", 1.0);
    defer layout.deinit(testing.allocator);
    const size = text.measureText("ab\ncd", 1.0);
    try testing.expectEqual(size.width, layout.size.width);
    try testing.expectEqual(size.height, layout.size.height);
    try testing.expectEqual(@as(usize, 4), layout.glyphs.len);
    try testing.expectEqual(@as(usize, 0), layout.cursorAt(0, 0));
    const range = layout.selection(3, 1);
    try testing.expectEqual(@as(usize, 1), range.start);
    try testing.expectEqual(@as(usize, 3), range.end);
}

test "TrueType layout is shared and covers supported Unicode code points" {
    var atlas = try text.TtfAtlas.bake(testing.allocator, text.FIRA_SANS_REGULAR, 28.0);
    defer atlas.deinit();
    const sample = "café Жλ\nnaïve";
    var layout = try atlas.layoutText(testing.allocator, sample, 28.0);
    defer layout.deinit(testing.allocator);
    const measured = atlas.measureText(sample, 28.0);
    try testing.expectEqual(measured.width, layout.size.width);
    try testing.expectEqual(measured.height, layout.size.height);
    try testing.expect(layout.glyphs.len > 8);
    try testing.expectEqual(@as(u21, 'é'), layout.glyphs[3].codepoint);
    try testing.expectEqual(layout.cursorAt(0, 0), atlas.cursorAt(sample, 28.0, 0, 0));

    var quads: std.ArrayList(text.TextQuad) = .empty;
    defer quads.deinit(testing.allocator);
    try atlas.emitTextQuads(testing.allocator, &quads, 0, 0, sample, 28.0, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
    try testing.expect(quads.items.len > 0);
    try testing.expect(quads.items[0].x < layout.size.width);

    // Fira Sans contains the combining acute. It stays in the base grapheme and adds no width.
    try testing.expect(atlas.glyph(0x0301) != atlas.glyph('?'));
    const combined = atlas.measureText("e\u{0301}", 28.0);
    try testing.expectEqual(atlas.measureText("e", 28.0).width, combined.width);
    var combined_layout = try atlas.layoutText(testing.allocator, "e\u{0301}", 28.0);
    defer combined_layout.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), combined_layout.clusters.len);
    try testing.expectEqual(@as(usize, 0), combined_layout.cursorAt(0, 0));
    try testing.expectEqual("e\u{0301}".len, combined_layout.cursorAt(1000, 0));

    const axes = [_]text.ttf_atlas.FontAxis{.{ .tag = "wght".*, .value = 700 }};
    var varied = try text.TtfAtlas.bakeWithAxes(testing.allocator, text.FIRA_SANS_REGULAR, 28.0, &axes);
    defer varied.deinit();
    try testing.expectEqual(atlas.measureText("Hi", 28.0).width, varied.measureText("Hi", 28.0).width);
    try testing.expect(text.ttf_atlas.variationCacheKey(text.FIRA_SANS_REGULAR, 28.0, &.{}) != text.ttf_atlas.variationCacheKey(text.FIRA_SANS_REGULAR, 28.0, &axes));

    const variable = try variableWeightFont(testing.allocator);
    defer testing.allocator.free(variable);
    var light = try text.TtfAtlas.bakeWithAxes(testing.allocator, variable, 32.0, &.{.{ .tag = "wght".*, .value = 400 }});
    defer light.deinit();
    var heavy = try text.TtfAtlas.bakeWithAxes(testing.allocator, variable, 32.0, &.{.{ .tag = "wght".*, .value = 900 }});
    defer heavy.deinit();
    try testing.expect(!std.mem.eql(u8, light.rgba_pixels, heavy.rgba_pixels));
    try testing.expect(heavy.measureText("A", 32.0).width != light.measureText("A", 32.0).width);
}

extern fn stbtt_InitFont(info: *anyopaque, data: [*]const u8, offset: c_int) c_int;

test "in-tree baker does not load a CFF2 outline table" {
    // stb_truetype looks up `CFF ` and never `CFF2`. A font with only `CFF2` cannot initialize.
    var font: [12 + 16 + 8]u8 = @splat(0);
    font[0] = 'O';
    font[1] = 'T';
    font[2] = 'T';
    font[3] = 'O';
    font[5] = 1;
    @memcpy(font[12..16], "CFF2");
    font[23] = 28;
    font[27] = 4;
    var info: [256]u8 align(8) = @splat(0);
    try testing.expectEqual(@as(c_int, 0), stbtt_InitFont(&info, &font, 0));
}

fn pushU16(list: *std.ArrayList(u8), value: u16) !void {
    try list.append(std.testing.allocator, @intCast(value >> 8));
    try list.append(std.testing.allocator, @intCast(value & 0xff));
}

fn pushI16(list: *std.ArrayList(u8), value: i16) !void {
    try pushU16(list, @bitCast(value));
}

fn pushU32(list: *std.ArrayList(u8), value: u32) !void {
    try list.append(std.testing.allocator, @intCast(value >> 24));
    try list.append(std.testing.allocator, @intCast((value >> 16) & 0xff));
    try list.append(std.testing.allocator, @intCast((value >> 8) & 0xff));
    try list.append(std.testing.allocator, @intCast(value & 0xff));
}

fn pad4(list: *std.ArrayList(u8)) !void {
    while (list.items.len % 4 != 0) try list.append(std.testing.allocator, 0);
}

fn variableWeightFont(allocator: std.mem.Allocator) ![]u8 {
    _ = allocator;
    const gpa = std.testing.allocator;
    var glyf: std.ArrayList(u8) = .empty;
    defer glyf.deinit(gpa);
    // Glyph 1 is a square. The heavy instance moves the right and top edges outward.
    try pushI16(&glyf, 1);
    try pushI16(&glyf, 100);
    try pushI16(&glyf, 0);
    try pushI16(&glyf, 500);
    try pushI16(&glyf, 400);
    try pushU16(&glyf, 3);
    try pushU16(&glyf, 0);
    try glyf.appendSlice(gpa, &.{ 1, 1, 1, 1 });
    try pushI16(&glyf, 100);
    try pushI16(&glyf, 400);
    try pushI16(&glyf, 0);
    try pushI16(&glyf, -400);
    try pushI16(&glyf, 0);
    try pushI16(&glyf, 400);
    try pushI16(&glyf, -400);
    try pushI16(&glyf, 0);
    try pad4(&glyf);

    var loca: std.ArrayList(u8) = .empty;
    defer loca.deinit(gpa);
    try pushU16(&loca, 0);
    try pushU16(&loca, 0);
    try pushU16(&loca, @intCast(glyf.items.len / 2));

    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(gpa);
    try head.appendNTimes(gpa, 0, 18);
    try pushU16(&head, 1000);
    try head.appendNTimes(gpa, 0, 30);
    try pushI16(&head, 0);
    try head.appendNTimes(gpa, 0, 2);

    var hhea: std.ArrayList(u8) = .empty;
    defer hhea.deinit(gpa);
    try hhea.appendNTimes(gpa, 0, 4);
    try pushI16(&hhea, 800);
    try pushI16(&hhea, -200);
    try hhea.appendNTimes(gpa, 0, 26);
    try pushU16(&hhea, 2);

    var hmtx: std.ArrayList(u8) = .empty;
    defer hmtx.deinit(gpa);
    try pushU16(&hmtx, 500);
    try pushI16(&hmtx, 0);
    try pushU16(&hmtx, 700);
    try pushI16(&hmtx, 100);

    var maxp: std.ArrayList(u8) = .empty;
    defer maxp.deinit(gpa);
    try pushU32(&maxp, 0x00010000);
    try pushU16(&maxp, 2);
    try maxp.appendNTimes(gpa, 0, 26);

    var cmap: std.ArrayList(u8) = .empty;
    defer cmap.deinit(gpa);
    try pushU16(&cmap, 0);
    try pushU16(&cmap, 1);
    try pushU16(&cmap, 3);
    try pushU16(&cmap, 1);
    try pushU32(&cmap, 12);
    try pushU16(&cmap, 4);
    try pushU16(&cmap, 32);
    try pushU16(&cmap, 0);
    try pushU16(&cmap, 4);
    try pushU16(&cmap, 4);
    try pushU16(&cmap, 1);
    try pushU16(&cmap, 0);
    try pushU16(&cmap, 'A');
    try pushU16(&cmap, 0xffff);
    try pushU16(&cmap, 0);
    try pushU16(&cmap, 'A');
    try pushU16(&cmap, 0xffff);
    try pushI16(&cmap, 1 - 'A');
    try pushI16(&cmap, 1);
    try pushU16(&cmap, 0);
    try pushU16(&cmap, 0);

    var fvar: std.ArrayList(u8) = .empty;
    defer fvar.deinit(gpa);
    try pushU16(&fvar, 1);
    try pushU16(&fvar, 0);
    try pushU16(&fvar, 16);
    try pushU16(&fvar, 2);
    try pushU16(&fvar, 1);
    try pushU16(&fvar, 20);
    try pushU16(&fvar, 0);
    try pushU16(&fvar, 0);
    try fvar.appendSlice(gpa, "wght");
    try pushU32(&fvar, 100 << 16);
    try pushU32(&fvar, 400 << 16);
    try pushU32(&fvar, 900 << 16);
    try pushU16(&fvar, 0);
    try pushU16(&fvar, 256);

    var gvar: std.ArrayList(u8) = .empty;
    defer gvar.deinit(gpa);
    try pushU16(&gvar, 1);
    try pushU16(&gvar, 0);
    try pushU16(&gvar, 1);
    try pushU16(&gvar, 0);
    try pushU32(&gvar, 0);
    try pushU16(&gvar, 2);
    try pushU16(&gvar, 0);
    const gvar_header_len: u32 = 20 + 6;
    try pushU32(&gvar, gvar_header_len);
    try pushU16(&gvar, 0);
    try pushU16(&gvar, 0);
    try pushU16(&gvar, 0);
    var tuple_data: std.ArrayList(u8) = .empty;
    defer tuple_data.deinit(gpa);
    try tuple_data.append(gpa, 0); // all points, including the four phantoms
    try tuple_data.append(gpa, 0x47); // eight X deltas stored as words
    for ([_]i16{ 0, 200, 200, 0, 0, 200, 0, 0 }) |delta| try pushI16(&tuple_data, delta);
    try tuple_data.append(gpa, 0x47); // eight Y deltas stored as words
    for ([_]i16{ 0, 0, 200, 200, 0, 0, 0, 0 }) |delta| try pushI16(&tuple_data, delta);
    if (tuple_data.items.len % 2 != 0) try tuple_data.append(gpa, 0);

    const glyph_data_len: u16 = 4 + 6 + @as(u16, @intCast(tuple_data.items.len));
    // Short offsets are stored divided by two.
    gvar.items[gvar.items.len - 2] = @intCast(glyph_data_len >> 9);
    gvar.items[gvar.items.len - 1] = @intCast((glyph_data_len >> 1) & 0xff);
    try pushU16(&gvar, 1);
    try pushU16(&gvar, 10);
    try pushU16(&gvar, @intCast(tuple_data.items.len));
    try pushU16(&gvar, 0xA000);
    try pushI16(&gvar, 0x4000);
    try gvar.appendSlice(gpa, tuple_data.items);
    try pad4(&gvar);

    const tables = [_]struct { tag: *const [4]u8, bytes: []const u8 }{
        .{ .tag = "cmap", .bytes = cmap.items },
        .{ .tag = "glyf", .bytes = glyf.items },
        .{ .tag = "head", .bytes = head.items },
        .{ .tag = "hhea", .bytes = hhea.items },
        .{ .tag = "hmtx", .bytes = hmtx.items },
        .{ .tag = "loca", .bytes = loca.items },
        .{ .tag = "maxp", .bytes = maxp.items },
        .{ .tag = "fvar", .bytes = fvar.items },
        .{ .tag = "gvar", .bytes = gvar.items },
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try pushU32(&out, 0x00010000);
    try pushU16(&out, tables.len);
    try pushU16(&out, 128);
    try pushU16(&out, 3);
    try pushU16(&out, 16);
    var offset: u32 = 12 + tables.len * 16;
    for (tables) |table| {
        try out.appendSlice(gpa, table.tag);
        try pushU32(&out, 0);
        try pushU32(&out, offset);
        try pushU32(&out, @intCast(table.bytes.len));
        offset += @intCast((table.bytes.len + 3) & ~@as(usize, 3));
    }
    for (tables) |table| {
        try out.appendSlice(gpa, table.bytes);
        try pad4(&out);
    }
    return out.toOwnedSlice(gpa);
}

test "grapheme cursor, Arabic shaping, Indic clusters, and bidi order" {
    const acute = "e\u{0301}";
    try testing.expectEqual(acute.len, text.clusters.nextGrapheme(acute, 0));
    try testing.expectEqual(@as(usize, 0), text.clusters.prevGrapheme(acute, acute.len));

    const family = "👨\u{200D}👩\u{200D}👧";
    try testing.expectEqual(family.len, text.clusters.nextGrapheme(family, 0));

    // क + virama + ष is one Devanagari cluster.
    const indic = "क्ष";
    try testing.expectEqual(indic.len, text.clusters.nextGrapheme(indic, 0));

    const beh = text.clusters.shapeArabic(null, 0x0628, 0x0628);
    const beh_final = text.clusters.shapeArabic(0x0628, 0x0628, null);
    try testing.expectEqual(@as(u21, 0xFE91), beh);
    try testing.expectEqual(@as(u21, 0xFE90), beh_final);

    var layout = try text.layoutText(testing.allocator, "اب12", 1.0);
    defer layout.deinit(testing.allocator);
    try testing.expect(layout.glyphs.len >= 4);
    // The Arabic run is reversed; the digits stay left to right after it.
    try testing.expect(layout.clusters[0].x > layout.clusters[1].x);
    try testing.expect(layout.clusters[2].x < layout.clusters[3].x);
    const measured = text.measureText("e\u{0301}", 1.0);
    try testing.expectEqual(text.measureText("e", 1.0).width, measured.width);
    var combined = try text.layoutText(testing.allocator, "e\u{0301}", 1.0);
    defer combined.deinit(testing.allocator);
    try testing.expectEqual(measured.width, combined.size.width);
    const mid = combined.selection(1, 2);
    try testing.expectEqual(@as(usize, 0), mid.start);
    try testing.expectEqual("e\u{0301}".len, mid.end);

    const Provider = struct {
        fn provide(_: ?*anyopaque, allocator: std.mem.Allocator, request: text.LayoutRequest) anyerror!text.TextLayout {
            return text.layoutTextDirected(allocator, request.text, request.scale, .ltr);
        }
    };
    var provided = try text.layoutWith(.{ .layout = Provider.provide }, testing.allocator, .{ .text = "ab", .scale = 1 });
    defer provided.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), provided.clusters.len);
}

fn glyphHasInk(atlas: *const text.TtfAtlas, cp: u21) bool {
    const g = atlas.glyph(cp);
    if (g.xadvance < 0 or g.x1 <= g.x0 or g.y1 <= g.y0) return false;
    var y: u32 = g.y0;
    while (y < g.y1) : (y += 1) {
        var x: u32 = g.x0;
        while (x < g.x1) : (x += 1) {
            const i = (@as(usize, y) * atlas.width + x) * 4 + 3;
            if (atlas.rgba_pixels[i] != 0) return true;
        }
    }
    return false;
}

test "unicode fixture draws Arabic, Devanagari, combining marks, and composed emoji" {
    var fira = try text.TtfAtlas.bake(testing.allocator, text.FIRA_SANS_REGULAR, 16.0);
    defer fira.deinit();
    try testing.expectEqual(fira.glyph('?').x0, fira.glyph(0x0628).x0);
    try testing.expectEqual(fira.glyph('?').y0, fira.glyph(0x0628).y0);

    var atlas = try text.TtfAtlas.bake(testing.allocator, text.UNICODE_FIXTURE, 16.0);
    defer atlas.deinit();
    const beh_initial = text.clusters.shapeArabic(null, 0x0628, 0x0628);
    try testing.expect(atlas.glyph(0x0628) != atlas.glyph('?'));
    try testing.expect(atlas.glyph(beh_initial) != atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x0661) != atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x0915) != atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x094D) != atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x0937) != atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x0301) != atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x1F468) != atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x1F469) != atlas.glyph('?'));
    try testing.expect(atlas.glyph(0x1F467) != atlas.glyph('?'));
    try testing.expect(atlas.hasGlyph(text.ttf_atlas.composed_family_codepoint));
    try testing.expect(glyphHasInk(&atlas, 0x0628));
    try testing.expect(glyphHasInk(&atlas, beh_initial));
    try testing.expect(glyphHasInk(&atlas, 0x0661));
    try testing.expect(glyphHasInk(&atlas, 0x0915));
    try testing.expect(glyphHasInk(&atlas, 0x094D));
    try testing.expect(glyphHasInk(&atlas, 0x0301));
    try testing.expect(glyphHasInk(&atlas, 0x1F468));
    try testing.expect(glyphHasInk(&atlas, 0x1F469));
    try testing.expect(glyphHasInk(&atlas, 0x1F467));
    try testing.expect(glyphHasInk(&atlas, text.ttf_atlas.composed_family_codepoint));

    const arabic = "ب١";
    var quads: std.ArrayList(text.TextQuad) = .empty;
    defer quads.deinit(testing.allocator);
    try atlas.emitTextQuads(testing.allocator, &quads, 0, 0, arabic, 16.0, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
    try testing.expect(quads.items.len >= 2);

    var layout = try atlas.layoutText(testing.allocator, "e\u{0301}", 16.0);
    defer layout.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), layout.clusters.len);
    const family = text.ttf_atlas.family_sequence;
    try testing.expectEqual(family.len, text.clusters.nextGrapheme(family, 0));
    var family_layout = try atlas.layoutText(testing.allocator, family, 16.0);
    defer family_layout.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), family_layout.glyphs.len);
    try testing.expectEqual(text.ttf_atlas.composed_family_codepoint, family_layout.glyphs[0].codepoint);
    try testing.expectEqual(family.len, family_layout.clusters[0].byte_end);
    var emoji_quads: std.ArrayList(text.TextQuad) = .empty;
    defer emoji_quads.deinit(testing.allocator);
    try atlas.emitTextQuads(testing.allocator, &emoji_quads, 0, 0, family, 16.0, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
    try testing.expectEqual(@as(usize, 1), emoji_quads.items.len);
    try testing.expect(!fira.hasGlyph(0x0628));
    try testing.expect(atlas.hasGlyph(0x0628));
}

test "TrueType cursor treats a combining mark as part of its base" {
    var atlas = try text.TtfAtlas.bake(testing.allocator, text.FIRA_SANS_REGULAR, 28.0);
    defer atlas.deinit();
    var layout = try atlas.layoutText(testing.allocator, "aبب", 28.0);
    defer layout.deinit(testing.allocator);
    try testing.expect(layout.glyphs[1].codepoint != 0x0628 or layout.glyphs[2].codepoint != 0x0628);
}
