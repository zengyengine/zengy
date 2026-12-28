//! Grapheme clusters, simple bidirectional runs, and optional shaping for the text layout.
//!
//! The simple profile keeps one drawable glyph per code point. Cursor, selection, and
//! measurement treat an extended grapheme as one unit. A caller can replace the layout
//! through `LayoutProvider` without changing the atlas.

const std = @import("std");

/// Paragraph direction requested by a layout consumer.
pub const Direction = enum {
    /// Detect the first strong character. Left-to-right when none is strong.
    auto,
    ltr,
    rtl,
};

/// One user-perceived character. `byte_end` is exclusive.
pub const Grapheme = struct {
    byte_start: usize,
    byte_end: usize,
};

/// True when `cp` continues the previous grapheme instead of starting a new one.
pub fn extendsGrapheme(cp: u21) bool {
    return isCombining(cp) or isVariationSelector(cp) or isEmojiModifier(cp) or cp == 0x200D or cp == 0x200C or isVirama(cp);
}

/// True when `cp` is a right-to-left letter.
pub fn isRtl(cp: u21) bool {
    return (cp >= 0x0590 and cp <= 0x08FF) or (cp >= 0xFB1D and cp <= 0xFDFF) or (cp >= 0xFE70 and cp <= 0xFEFF);
}

/// Byte index of the next grapheme boundary after `pos`. `pos` is clamped to a code-point boundary.
pub fn nextGrapheme(text: []const u8, pos: usize) usize {
    var i = floorBoundary(text, pos);
    if (i >= text.len) return text.len;
    const first = decode(text, &i);
    if (first == '\r' and i < text.len) {
        var look = i;
        if (decode(text, &look) == '\n') return look;
    }
    // Regional indicators form a pair.
    if (isRegional(first)) {
        if (i < text.len) {
            var look = i;
            const second = decode(text, &look);
            if (isRegional(second)) i = look;
        }
        return i;
    }
    while (i < text.len) {
        var look = i;
        const cp = decode(text, &look);
        if (cp == 0x200D) {
            i = look;
            if (i < text.len) _ = decode(text, &i);
            continue;
        }
        if (!extendsGrapheme(cp)) break;
        i = look;
        // A virama joins the following consonant into the same cluster.
        if (isVirama(cp) and i < text.len) {
            var after = i;
            const next = decode(text, &after);
            if (next != '\n' and next != '\r') i = after;
        }
    }
    return i;
}

/// Byte index of the grapheme boundary before `pos`. Zero stays zero.
pub fn prevGrapheme(text: []const u8, pos: usize) usize {
    const end = floorBoundary(text, pos);
    if (end == 0) return 0;
    var start: usize = 0;
    var cursor: usize = 0;
    while (cursor < end) {
        start = cursor;
        cursor = nextGrapheme(text, cursor);
    }
    return start;
}

/// Snaps `pos` down to the start of the grapheme that contains it, or to `text.len`.
pub fn snapGrapheme(text: []const u8, pos: usize) usize {
    const clamped = @min(pos, text.len);
    var cursor: usize = 0;
    while (cursor < text.len) {
        const next = nextGrapheme(text, cursor);
        if (clamped < next) return cursor;
        if (clamped == next) return next;
        cursor = next;
    }
    return text.len;
}

/// Shapes one Arabic letter from its neighbors. Returns `cp` when the letter does not join.
pub fn shapeArabic(prev: ?u21, cp: u21, next: ?u21) u21 {
    const form = arabicForm(cp) orelse return cp;
    const joins_prev = if (prev) |p| arabicConnectsForward(p) and arabicConnectsBackward(cp) else false;
    const joins_next = if (next) |n| arabicConnectsForward(cp) and arabicConnectsBackward(n) else false;
    const index: usize = if (joins_prev and joins_next) 3 else if (joins_prev) 1 else if (joins_next) 2 else 0;
    return form[index];
}

/// Reorders `count` cluster advances on one line into visual order. `xs` and `advances` are updated in place.
/// `codepoints` is the first code point of each cluster. The returned slice is the visual order of cluster indices.
pub fn visualOrder(
    allocator: std.mem.Allocator,
    codepoints: []const u21,
    direction: Direction,
) ![]usize {
    const order = try allocator.alloc(usize, codepoints.len);
    for (order, 0..) |*slot, index| slot.* = index;
    if (codepoints.len == 0) return order;

    const rtl_paragraph = switch (direction) {
        .rtl => true,
        .ltr => false,
        .auto => firstStrongRtl(codepoints),
    };
    if (!rtl_paragraph and !containsRtl(codepoints)) return order;

    // Build directional runs, then reverse the run sequence for an RTL paragraph.
    var runs: std.ArrayList(Run) = .empty;
    defer runs.deinit(allocator);
    var start: usize = 0;
    var run_rtl = clusterRtl(codepoints[0]);
    for (codepoints, 0..) |cp, index| {
        const rtl = clusterRtl(cp);
        if (index == 0) {
            run_rtl = rtl;
            continue;
        }
        if (rtl != run_rtl) {
            try runs.append(allocator, .{ .start = start, .end = index, .rtl = run_rtl });
            start = index;
            run_rtl = rtl;
        }
    }
    try runs.append(allocator, .{ .start = start, .end = codepoints.len, .rtl = run_rtl });

    var written: usize = 0;
    if (rtl_paragraph) {
        var run_index = runs.items.len;
        while (run_index > 0) {
            run_index -= 1;
            written = writeRun(order, written, runs.items[run_index]);
        }
    } else {
        for (runs.items) |run| written = writeRun(order, written, run);
    }
    return order;
}

const Run = struct { start: usize, end: usize, rtl: bool };

fn writeRun(order: []usize, written: usize, run: Run) usize {
    var cursor = written;
    if (run.rtl) {
        var index = run.end;
        while (index > run.start) {
            index -= 1;
            order[cursor] = index;
            cursor += 1;
        }
    } else {
        var index = run.start;
        while (index < run.end) : (index += 1) {
            order[cursor] = index;
            cursor += 1;
        }
    }
    return cursor;
}

fn clusterRtl(cp: u21) bool {
    if (cp >= '0' and cp <= '9') return false;
    return isRtl(cp);
}

fn containsRtl(codepoints: []const u21) bool {
    for (codepoints) |cp| if (isRtl(cp)) return true;
    return false;
}

fn firstStrongRtl(codepoints: []const u21) bool {
    for (codepoints) |cp| {
        if (isRtl(cp)) return true;
        if (cp > 0x40) return false;
    }
    return false;
}

fn isCombining(cp: u21) bool {
    return (cp >= 0x0300 and cp <= 0x036F) or
        (cp >= 0x0483 and cp <= 0x0489) or
        (cp >= 0x0591 and cp <= 0x05BD) or
        cp == 0x05BF or
        (cp >= 0x05C1 and cp <= 0x05C2) or
        (cp >= 0x05C4 and cp <= 0x05C5) or
        cp == 0x05C7 or
        (cp >= 0x0610 and cp <= 0x061A) or
        (cp >= 0x064B and cp <= 0x065F) or
        cp == 0x0670 or
        (cp >= 0x06D6 and cp <= 0x06DC) or
        (cp >= 0x06DF and cp <= 0x06E4) or
        (cp >= 0x06E7 and cp <= 0x06E8) or
        (cp >= 0x06EA and cp <= 0x06ED) or
        cp == 0x0711 or
        (cp >= 0x0730 and cp <= 0x074A) or
        (cp >= 0x0900 and cp <= 0x0903) or
        (cp >= 0x093A and cp <= 0x094F) or
        (cp >= 0x0951 and cp <= 0x0957) or
        (cp >= 0x0962 and cp <= 0x0963) or
        (cp >= 0x1AB0 and cp <= 0x1AFF) or
        (cp >= 0x1DC0 and cp <= 0x1DFF) or
        (cp >= 0x20D0 and cp <= 0x20FF) or
        (cp >= 0xFE20 and cp <= 0xFE2F);
}

fn isVariationSelector(cp: u21) bool {
    return (cp >= 0xFE00 and cp <= 0xFE0F) or (cp >= 0xE0100 and cp <= 0xE01EF);
}

fn isEmojiModifier(cp: u21) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF;
}

fn isRegional(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

fn isVirama(cp: u21) bool {
    return cp == 0x094D or cp == 0x09CD or cp == 0x0A4D or cp == 0x0ACD or cp == 0x0B4D or cp == 0x0BCD or cp == 0x0C4D or cp == 0x0CCD or cp == 0x0D4D;
}

fn arabicConnectsForward(cp: u21) bool {
    return arabicForm(cp) != null and cp != 0x0621 and cp != 0x0622 and cp != 0x0623 and cp != 0x0624 and cp != 0x0625 and cp != 0x0627 and cp != 0x0629 and cp != 0x062F and cp != 0x0630 and cp != 0x0631 and cp != 0x0632 and cp != 0x0648 and cp != 0x0649;
}

fn arabicConnectsBackward(cp: u21) bool {
    return arabicForm(cp) != null;
}

/// Isolated, final, initial, and medial presentation forms for the Arabic letters this profile shapes.
fn arabicForm(cp: u21) ?[4]u21 {
    return switch (cp) {
        0x0628 => .{ 0xFE8F, 0xFE90, 0xFE91, 0xFE92 }, // beh
        0x062A => .{ 0xFE95, 0xFE96, 0xFE97, 0xFE98 }, // teh
        0x062B => .{ 0xFE99, 0xFE9A, 0xFE9B, 0xFE9C },
        0x062C => .{ 0xFE9D, 0xFE9E, 0xFE9F, 0xFEA0 },
        0x062D => .{ 0xFEA1, 0xFEA2, 0xFEA3, 0xFEA4 },
        0x062E => .{ 0xFEA5, 0xFEA6, 0xFEA7, 0xFEA8 },
        0x0633 => .{ 0xFEB1, 0xFEB2, 0xFEB3, 0xFEB4 }, // seen
        0x0634 => .{ 0xFEB5, 0xFEB6, 0xFEB7, 0xFEB8 },
        0x0635 => .{ 0xFEB9, 0xFEBA, 0xFEBB, 0xFEBC },
        0x0636 => .{ 0xFEBD, 0xFEBE, 0xFEBF, 0xFEC0 },
        0x0637 => .{ 0xFEC1, 0xFEC2, 0xFEC3, 0xFEC4 },
        0x0638 => .{ 0xFEC5, 0xFEC6, 0xFEC7, 0xFEC8 },
        0x0639 => .{ 0xFEC9, 0xFECA, 0xFECB, 0xFECC },
        0x063A => .{ 0xFECD, 0xFECE, 0xFECF, 0xFED0 },
        0x0641 => .{ 0xFED1, 0xFED2, 0xFED3, 0xFED4 },
        0x0642 => .{ 0xFED5, 0xFED6, 0xFED7, 0xFED8 },
        0x0643 => .{ 0xFED9, 0xFEDA, 0xFEDB, 0xFEDC },
        0x0644 => .{ 0xFEDD, 0xFEDE, 0xFEDF, 0xFEE0 }, // lam
        0x0645 => .{ 0xFEE1, 0xFEE2, 0xFEE3, 0xFEE4 }, // meem
        0x0646 => .{ 0xFEE5, 0xFEE6, 0xFEE7, 0xFEE8 }, // noon
        0x0647 => .{ 0xFEE9, 0xFEEA, 0xFEEB, 0xFEEC },
        0x064A => .{ 0xFEF1, 0xFEF2, 0xFEF3, 0xFEF4 }, // yeh
        0x0627 => .{ 0xFE8D, 0xFE8E, 0xFE8D, 0xFE8E }, // alef
        0x062F => .{ 0xFEA9, 0xFEAA, 0xFEA9, 0xFEAA },
        0x0631 => .{ 0xFEAD, 0xFEAE, 0xFEAD, 0xFEAE },
        0x0648 => .{ 0xFEED, 0xFEEE, 0xFEED, 0xFEEE },
        else => null,
    };
}

fn floorBoundary(text: []const u8, pos: usize) usize {
    var p = @min(pos, text.len);
    while (p > 0 and p < text.len and (text[p] & 0xC0) == 0x80) p -= 1;
    return p;
}

fn decode(text: []const u8, i: *usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[i.*]) catch {
        i.* += 1;
        return 0xFFFD;
    };
    if (i.* + len > text.len) {
        i.* += 1;
        return 0xFFFD;
    }
    const cp = std.unicode.utf8Decode(text[i.* .. i.* + len]) catch {
        i.* += 1;
        return 0xFFFD;
    };
    i.* += len;
    return cp;
}
