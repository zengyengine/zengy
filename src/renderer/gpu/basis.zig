//! Decoder for Basis Universal images inside KTX2 files: ETC1S (BasisLZ) and UASTC LDR 4x4.
//!
//! Both formats are meant to be turned into something the device samples, so the functions here give RGBA8 texels.
//! `texture_data.parse` calls them and compresses the result again when asked to.

const std = @import("std");
const astc_codec = @import("astc_codec.zig");
const bptc_codec = @import("bptc_codec.zig");
const etc_codec = @import("etc_codec.zig");

pub const Error = error{ InvalidTextureData, OutOfMemory };

/// Copies a 4x4 block into an image, cut at the right and bottom edges.
fn store(pixels: []u8, width: u32, height: u32, bx: usize, by: usize, texels: *const [16][4]u8) void {
    for (texels, 0..) |texel, i| {
        const x = bx * 4 + i % 4;
        const y = by * 4 + i / 4;
        if (x < width and y < height) pixels[(y * width + x) * 4 ..][0..4].* = texel;
    }
}

/// Blocks that cover `texels` texels.
fn blockCount(texels: u32) u32 {
    return texels / 4 + @intFromBool(texels % 4 != 0);
}

// ---------------------------------------------------------------------------------------------
// ETC1S
// ---------------------------------------------------------------------------------------------

/// Reads bits from the low end of each byte. Past the end it gives zeros, and `overrun` tells.
const BitReader = struct {
    bytes: []const u8,
    at: usize = 0,
    buffer: u64 = 0,
    filled: u7 = 0,
    /// Zero bits that did not come from `bytes`.
    padding: usize = 0,

    fn peek(self: *BitReader, count: u5) u32 {
        while (self.filled < count) {
            const byte: u64 = if (self.at < self.bytes.len) self.bytes[self.at] else 0;
            if (self.at < self.bytes.len) self.at += 1 else self.padding += 8;
            self.buffer |= byte << @intCast(self.filled);
            self.filled += 8;
        }
        return @intCast(self.buffer & ((@as(u64, 1) << count) - 1));
    }

    fn skip(self: *BitReader, count: u5) void {
        self.buffer >>= count;
        self.filled -= count;
    }

    fn take(self: *BitReader, count: u5) u32 {
        const value = self.peek(count);
        self.skip(count);
        return value;
    }

    /// Number stored in groups of `group` bits, each followed by a bit that tells whether another one comes.
    fn takeGroups(self: *BitReader, group: u4) Error!u32 {
        var value: u64 = 0;
        var shift: u6 = 0;
        while (shift < 32) : (shift += group) {
            const part = self.take(@as(u5, group) + 1);
            value |= @as(u64, part & ((@as(u32, 1) << group) - 1)) << shift;
            if (part >> group == 0) return std.math.cast(u32, value) orelse error.InvalidTextureData;
        }
        return error.InvalidTextureData;
    }

    /// True once more bits were used than the data has.
    fn overrun(self: *const BitReader) bool {
        return self.padding > self.filled;
    }
};

/// Canonical Huffman code. The bits of a code come top bit first.
const Huffman = struct {
    const max_length = 16;
    const lookup_bits = 10;

    /// Symbols by code length, then by value.
    symbols: []u16 = &.{},
    counts: [max_length + 1]u16 = @splat(0),
    /// Symbol and length for the next `lookup_bits` bits. Length 0 marks a longer code.
    lookup: [1 << lookup_bits]struct { symbol: u16, length: u8 } = undefined,

    fn deinit(self: *Huffman, allocator: std.mem.Allocator) void {
        allocator.free(self.symbols);
        self.* = undefined;
    }

    /// Builds the code from the length of each symbol, 0 for an unused one.
    fn init(allocator: std.mem.Allocator, lengths: []const u8) Error!Huffman {
        var self: Huffman = .{};
        var used: usize = 0;
        for (lengths) |length| {
            if (length > max_length) return error.InvalidTextureData;
            if (length == 0) continue;
            self.counts[length] += 1;
            used += 1;
        }
        if (used == 0) return error.InvalidTextureData;
        // The code must fill the space of codes exactly, except for one with a single symbol.
        var space: i64 = 1;
        for (self.counts[1..]) |count| {
            space = space * 2 - count;
            if (space < 0) return error.InvalidTextureData;
        }
        if (space != 0 and used != 1) return error.InvalidTextureData;

        self.symbols = try allocator.alloc(u16, used);
        var starts: [max_length + 1]u16 = @splat(0);
        for (1..max_length) |i| starts[i + 1] = starts[i] + self.counts[i];
        for (lengths, 0..) |length, symbol| {
            if (length == 0) continue;
            self.symbols[starts[length]] = @intCast(symbol);
            starts[length] += 1;
        }

        @memset(&self.lookup, .{ .symbol = 0, .length = 0 });
        var code: u32 = 0;
        var index: usize = 0;
        for (1..lookup_bits + 1) |length| {
            for (0..self.counts[length]) |_| {
                const reversed = @bitReverse(code) >> @intCast(32 - length);
                var slot: usize = reversed;
                while (slot < self.lookup.len) : (slot += @as(usize, 1) << @intCast(length)) {
                    self.lookup[slot] = .{ .symbol = self.symbols[index], .length = @intCast(length) };
                }
                code += 1;
                index += 1;
            }
            code <<= 1;
        }
        return self;
    }

    /// Reads a table: its symbol count, the code of the code lengths, then the lengths.
    fn read(allocator: std.mem.Allocator, bits: *BitReader) Error!Huffman {
        const total = bits.take(14);
        if (total == 0) return error.InvalidTextureData;
        const order = [21]u8{ 17, 18, 19, 20, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15, 16 };
        const stored = bits.take(5);
        if (stored == 0 or stored > order.len) return error.InvalidTextureData;
        var length_lengths: [order.len]u8 = @splat(0);
        for (order[0..stored]) |symbol| length_lengths[symbol] = @intCast(bits.take(3));
        var length_code: Huffman = try .init(allocator, &length_lengths);
        defer length_code.deinit(allocator);

        const lengths = try allocator.alloc(u8, total);
        defer allocator.free(lengths);
        @memset(lengths, 0);
        var at: usize = 0;
        while (at < total) {
            const symbol = try length_code.next(bits);
            const run: struct { u8, u32 } = switch (symbol) {
                0...16 => .{ @intCast(symbol), 1 },
                17 => .{ 0, bits.take(3) + 3 },
                18 => .{ 0, bits.take(7) + 11 },
                else => repeat: {
                    if (at == 0 or lengths[at - 1] == 0) return error.InvalidTextureData;
                    break :repeat .{ lengths[at - 1], if (symbol == 19) bits.take(2) + 3 else bits.take(7) + 7 };
                },
            };
            if (run[1] > total - at) return error.InvalidTextureData;
            @memset(lengths[at..][0..run[1]], run[0]);
            at += run[1];
        }
        return .init(allocator, lengths);
    }

    fn next(self: *const Huffman, bits: *BitReader) Error!u16 {
        const ahead = bits.peek(max_length);
        const entry = self.lookup[ahead & (self.lookup.len - 1)];
        if (entry.length != 0) {
            bits.skip(@intCast(entry.length));
            return entry.symbol;
        }
        var code: u32 = 0;
        var first: u32 = 0;
        var index: u32 = 0;
        for (1..max_length + 1) |length| {
            code |= ahead >> @intCast(length - 1) & 1;
            const count = self.counts[length];
            if (code < first + count) {
                bits.skip(@intCast(length));
                return self.symbols[index + code - first];
            }
            index += count;
            first = (first + count) << 1;
            code <<= 1;
        }
        return error.InvalidTextureData;
    }
};

/// The codebooks and Huffman tables that all ETC1S images of a file share.
pub const Etc1s = struct {
    /// Four colors of each endpoint, darkest first.
    palettes: [][4][3]u8,
    /// Index of each texel into the palette, two bits each, row-major.
    selectors: []u32,
    predictor: Huffman,
    endpoint_delta: Huffman,
    selector: Huffman,
    selector_run: Huffman,
    history_size: u32,

    pub fn deinit(self: *Etc1s, allocator: std.mem.Allocator) void {
        allocator.free(self.palettes);
        allocator.free(self.selectors);
        for ([_]*Huffman{ &self.predictor, &self.endpoint_delta, &self.selector, &self.selector_run }) |table| table.deinit(allocator);
        self.* = undefined;
    }

    /// Sizes and data of the codebooks, as the KTX2 file lists them.
    pub const Codebooks = struct {
        endpoint_count: u16,
        selector_count: u16,
        endpoints: []const u8,
        selectors: []const u8,
        tables: []const u8,
    };

    pub fn init(allocator: std.mem.Allocator, books: Codebooks) Error!Etc1s {
        if (books.endpoint_count == 0 or books.selector_count == 0) return error.InvalidTextureData;
        const palettes = try readEndpoints(allocator, books.endpoints, books.endpoint_count);
        errdefer allocator.free(palettes);
        const selectors = try readSelectors(allocator, books.selectors, books.selector_count);
        errdefer allocator.free(selectors);

        var bits: BitReader = .{ .bytes = books.tables };
        var tables: [4]Huffman = undefined;
        var done: usize = 0;
        errdefer for (tables[0..done]) |*table| table.deinit(allocator);
        for (&tables) |*table| {
            table.* = try .read(allocator, &bits);
            done += 1;
        }
        const history_size = bits.take(13);
        if (history_size == 0 or bits.overrun()) return error.InvalidTextureData;
        return .{
            .palettes = palettes,
            .selectors = selectors,
            .predictor = tables[0],
            .endpoint_delta = tables[1],
            .selector = tables[2],
            .selector_run = tables[3],
            .history_size = history_size,
        };
    }

    fn readEndpoints(allocator: std.mem.Allocator, bytes: []const u8, count: u16) Error![][4][3]u8 {
        var bits: BitReader = .{ .bytes = bytes };
        // Three tables for the color steps, picked by the value before, then one for the brightness.
        var tables: [4]Huffman = undefined;
        var done: usize = 0;
        defer for (tables[0..done]) |*table| table.deinit(allocator);
        for (&tables) |*table| {
            table.* = try .read(allocator, &bits);
            done += 1;
        }
        const gray = bits.take(1) != 0;
        const palettes = try allocator.alloc([4][3]u8, count);
        errdefer allocator.free(palettes);
        var color = [3]u32{ 16, 16, 16 };
        var brightness: u32 = 0;
        for (palettes) |*palette| {
            brightness = (brightness + try tables[3].next(&bits)) & 7;
            for (color[0..if (gray) 1 else 3]) |*v| {
                const table: usize = if (v.* <= 9) 0 else if (v.* <= 21) 1 else 2;
                v.* = (v.* + try tables[table].next(&bits)) & 31;
            }
            const steps = etc_codec.modifiers[brightness];
            for (palette, [4]i32{ -steps[1], -steps[0], steps[0], steps[1] }) |*entry, step| {
                for (entry, 0..) |*v, c| {
                    const base = color[if (gray) 0 else c];
                    v.* = @intCast(std.math.clamp(@as(i32, @intCast(base << 3 | base >> 2)) + step, 0, 255));
                }
            }
        }
        if (bits.overrun()) return error.InvalidTextureData;
        return palettes;
    }

    fn readSelectors(allocator: std.mem.Allocator, bytes: []const u8, count: u16) Error![]u32 {
        var bits: BitReader = .{ .bytes = bytes };
        // Two flags for shared codebooks, which files never use.
        if (bits.take(2) != 0) return error.InvalidTextureData;
        const raw = bits.take(1) != 0;
        var table: ?Huffman = if (raw) null else Huffman.read(allocator, &bits) catch |err| switch (err) {
            // One selector needs no differences, so its table may be empty.
            error.InvalidTextureData => if (count == 1) null else return err,
            error.OutOfMemory => return err,
        };
        defer if (table) |*t| t.deinit(allocator);
        const selectors = try allocator.alloc(u32, count);
        errdefer allocator.free(selectors);
        var rows: [4]u8 = @splat(0);
        for (selectors, 0..) |*selector, i| {
            for (&rows) |*row| {
                if (table != null and i > 0) row.* ^= @truncate(try table.?.next(&bits)) else row.* = @intCast(bits.take(8));
            }
            selector.* = std.mem.readInt(u32, &rows, .little);
        }
        if (bits.overrun()) return error.InvalidTextureData;
        return selectors;
    }

    /// What a slice holds.
    pub const Target = enum {
        /// Red, green and blue. Alpha becomes 255.
        color,
        /// The green channel of the slice goes to alpha; the other channels stay.
        alpha,
    };

    /// Decodes one slice into `pixels`, which hold `width * height` RGBA8 texels.
    pub fn decodeSlice(self: *const Etc1s, allocator: std.mem.Allocator, data: []const u8, width: u32, height: u32, target: Target, pixels: []u8) Error!void {
        std.debug.assert(pixels.len == @as(usize, width) * height * 4);
        const columns = blockCount(width);
        const rows = blockCount(height);
        const total = @as(u64, columns) * rows;
        var bits: BitReader = .{ .bytes = data };

        // Endpoints of the row above, moved over as this row is decoded, and the predictors of the row below.
        const above = try allocator.alloc(u16, columns);
        defer allocator.free(above);
        @memset(above, 0);
        const saved = try allocator.alloc(u8, columns);
        defer allocator.free(saved);
        @memset(saved, 0);
        const history = try allocator.alloc(u32, self.history_size);
        defer allocator.free(history);
        @memset(history, 0);
        var rover = self.history_size / 2;

        var predictors: u32 = 0;
        var last_predictors: u32 = 0;
        var predictor_run: u32 = 0;
        var selector_run: u32 = 0;
        var endpoint: u32 = 0;
        for (0..rows) |by| {
            var above_left: u16 = 0;
            for (0..columns) |bx| {
                // One symbol holds the predictors of a square of four blocks.
                if (bx & 1 == 0) {
                    if (by & 1 == 0) {
                        if (predictor_run > 0) {
                            predictor_run -= 1;
                        } else {
                            const symbol = try self.predictor.next(&bits);
                            if (symbol > 256) return error.InvalidTextureData;
                            if (symbol == 256) predictor_run = try bits.takeGroups(4) +| 2 else last_predictors = symbol;
                        }
                        predictors = last_predictors;
                        saved[bx] = @intCast(predictors >> 4);
                    } else {
                        predictors = saved[bx];
                    }
                }
                const from_above = above[bx];
                switch (predictors & 3) {
                    0 => if (bx == 0) return error.InvalidTextureData,
                    1 => {
                        if (by == 0) return error.InvalidTextureData;
                        endpoint = from_above;
                    },
                    2 => {
                        if (bx == 0 or by == 0) return error.InvalidTextureData;
                        endpoint = above_left;
                    },
                    else => {
                        endpoint += try self.endpoint_delta.next(&bits);
                        if (endpoint >= self.palettes.len) endpoint -= @intCast(self.palettes.len);
                    },
                }
                predictors >>= 2;
                if (endpoint >= self.palettes.len) return error.InvalidTextureData;
                above_left = from_above;
                above[bx] = @intCast(endpoint);

                // A selector is new, or one of the recent ones, or repeats the most recent one.
                var symbol: u32 = @intCast(self.selectors.len);
                if (selector_run > 0) {
                    selector_run -= 1;
                } else {
                    symbol = try self.selector.next(&bits);
                    if (symbol == self.selectors.len + self.history_size) {
                        const run = try self.selector_run.next(&bits);
                        selector_run = (if (run == 63) try bits.takeGroups(7) else run) +| 3;
                        if (selector_run > total) return error.InvalidTextureData;
                        selector_run -= 1;
                        symbol = @intCast(self.selectors.len);
                    }
                }
                var selector = symbol;
                if (symbol >= self.selectors.len) {
                    const recent = symbol - self.selectors.len;
                    if (recent >= history.len) return error.InvalidTextureData;
                    selector = history[recent];
                    std.mem.swap(u32, &history[recent / 2], &history[recent]);
                } else {
                    history[rover] = symbol;
                    rover += 1;
                    if (rover == history.len) rover = self.history_size / 2;
                }

                const palette = &self.palettes[endpoint];
                const indices = self.selectors[selector];
                for (0..16) |i| {
                    const x = bx * 4 + i % 4;
                    const y = by * 4 + i / 4;
                    if (x >= width or y >= height) continue;
                    const color = palette[indices >> @intCast(i * 2) & 3];
                    const texel = pixels[(y * width + x) * 4 ..][0..4];
                    switch (target) {
                        .color => texel.* = .{ color[0], color[1], color[2], 255 },
                        .alpha => texel[3] = color[1],
                    }
                }
            }
            if (bits.overrun()) return error.InvalidTextureData;
        }
    }
};

// ---------------------------------------------------------------------------------------------
// UASTC
// ---------------------------------------------------------------------------------------------

const UastcMode = struct {
    /// Bits of the mode code and of the hints for other formats, which come before the block itself.
    header: u8,
    /// Channels of an end: 2 is brightness and alpha.
    channels: u8,
    regions: u8 = 1,
    dual: bool = false,
    /// Index of the endpoint range, as in the ASTC format.
    end_range: u8,
    weight_bits: u4,
};

/// The mode of a block of one color.
const flat_mode = 8;

const uastc_modes = [19]UastcMode{
    .{ .header = 4 + 15, .channels = 3, .end_range = 19, .weight_bits = 4 },
    .{ .header = 6 + 15, .channels = 3, .end_range = 20, .weight_bits = 2 },
    .{ .header = 5 + 15, .channels = 3, .regions = 2, .end_range = 8, .weight_bits = 3 },
    .{ .header = 5 + 15, .channels = 3, .regions = 3, .end_range = 7, .weight_bits = 2 },
    .{ .header = 5 + 15, .channels = 3, .regions = 2, .end_range = 12, .weight_bits = 2 },
    .{ .header = 5 + 15, .channels = 3, .end_range = 20, .weight_bits = 3 },
    .{ .header = 5 + 15, .channels = 3, .dual = true, .end_range = 18, .weight_bits = 2 },
    .{ .header = 5 + 15, .channels = 3, .regions = 2, .end_range = 12, .weight_bits = 2 },
    .{ .header = 5, .channels = 4, .end_range = 0, .weight_bits = 0 },
    .{ .header = 5 + 23, .channels = 4, .regions = 2, .end_range = 8, .weight_bits = 2 },
    .{ .header = 3 + 17, .channels = 4, .end_range = 13, .weight_bits = 4 },
    .{ .header = 2 + 17, .channels = 4, .dual = true, .end_range = 13, .weight_bits = 2 },
    .{ .header = 3 + 17, .channels = 4, .end_range = 19, .weight_bits = 3 },
    .{ .header = 5 + 23, .channels = 4, .dual = true, .end_range = 20, .weight_bits = 1 },
    .{ .header = 5 + 23, .channels = 4, .end_range = 20, .weight_bits = 2 },
    .{ .header = 7 + 23, .channels = 2, .end_range = 20, .weight_bits = 4 },
    .{ .header = 6 + 23, .channels = 2, .regions = 2, .end_range = 20, .weight_bits = 2 },
    .{ .header = 6 + 23, .channels = 2, .dual = true, .end_range = 20, .weight_bits = 2 },
    .{ .header = 4 + 15, .channels = 3, .end_range = 11, .weight_bits = 5 },
};

/// Code of each mode and its length in bits.
const uastc_codes = [19]struct { u8, u4 }{
    .{ 0x01, 4 }, .{ 0x35, 6 }, .{ 0x1d, 5 }, .{ 0x03, 5 }, .{ 0x13, 5 }, .{ 0x0b, 5 }, .{ 0x1b, 5 },
    .{ 0x07, 5 }, .{ 0x17, 5 }, .{ 0x0f, 5 }, .{ 0x02, 3 }, .{ 0x00, 2 }, .{ 0x06, 3 }, .{ 0x1f, 5 },
    .{ 0x0d, 5 }, .{ 0x05, 7 }, .{ 0x15, 6 }, .{ 0x25, 6 }, .{ 0x09, 4 },
};

/// Mode for the low seven bits of a block. 19 marks a reserved code.
const uastc_mode_of: [128]u8 = table: {
    @setEvalBranchQuota(10_000);
    var modes: [128]u8 = @splat(19);
    for (uastc_codes, 0..) |code, mode| {
        var at: usize = code[0];
        while (at < modes.len) : (at += 1 << code[1]) modes[at] = mode;
    }
    break :table modes;
};

/// ASTC partition seeds of the shapes a block can name: two regions, two regions of mode 7, three regions.
const seeds2 = [30]u16{
    28, 20,  16,  29, 91,  9,   107, 72,  149, 204, 50,  114, 496, 17,  78,
    39, 252, 828, 43, 156, 116, 210, 476, 273, 684, 359, 246, 195, 694, 524,
};
const seeds2_mode7 = [19]u16{ 36, 48, 61, 137, 161, 183, 226, 281, 302, 307, 479, 495, 593, 594, 605, 799, 812, 988, 993 };
const seeds3 = [11]u16{ 260, 74, 32, 156, 183, 15, 745, 0, 335, 902, 254 };

/// Decodes one UASTC block into RGBA8 texels.
pub fn decodeUastcBlock(block: *const [16]u8) Error![16][4]u8 {
    const mode_index = uastc_mode_of[block[0] & 127];
    if (mode_index >= uastc_modes.len) return error.InvalidTextureData;
    const mode = uastc_modes[mode_index];
    var bits: bptc_codec.Bits = .{ .rest = std.mem.readInt(u128, block, .little) };
    _ = bits.take(@intCast(mode.header));
    if (mode_index == flat_mode) {
        var color: [4]u8 = undefined;
        for (&color) |*v| v.* = @intCast(bits.take(8));
        return @splat(color);
    }

    var seed: u32 = 0;
    if (mode.regions > 1) {
        const shape = bits.take(if (mode.regions == 3) 4 else 5);
        const seeds: []const u16 = if (mode.regions == 3) &seeds3 else if (mode_index == 7) &seeds2_mode7 else &seeds2;
        if (shape >= seeds.len) return error.InvalidTextureData;
        seed = seeds[shape];
    }
    // Channel that uses the second set of weights. Brightness and alpha blocks always split off alpha.
    const second_plane: u32 = if (!mode.dual) 4 else if (mode.channels == 2) 3 else bits.take(2);

    // All trits or quints come first, packed as plain numbers, then the bits of every value.
    const range = astc_codec.ranges[mode.end_range];
    const base: u32, const per_group: usize = switch (range.extra) {
        .none => .{ 1, 1 },
        .trit => .{ 3, 5 },
        .quint => .{ 5, 3 },
    };
    const value_count: usize = @as(usize, mode.channels) * 2 * mode.regions;
    var digits: [18]u8 = @splat(0);
    if (range.extra != .none) {
        var at: usize = 0;
        while (at < value_count) : (at += per_group) {
            const group = digits[at..@min(at + per_group, value_count)];
            const widths: []const u4 = if (range.extra == .trit) &.{ 2, 4, 5, 7, 8 } else &.{ 3, 5, 7 };
            var number = bits.take(widths[group.len - 1]);
            for (group) |*digit| {
                digit.* = @intCast(number % base);
                number /= base;
            }
        }
    }
    var ends: [3][2][4]u8 = @splat(@splat(@splat(255)));
    for (0..value_count) |i| {
        const raw: u8 = @intCast(bits.take(range.bits) | @as(u32, digits[i]) << @intCast(range.bits));
        const value = astc_codec.unquantizeEnd(mode.end_range, raw);
        const pair = &ends[i / (@as(usize, mode.channels) * 2)];
        const channel = i / 2 % mode.channels;
        if (mode.channels == 2) {
            if (channel == 0) pair[i % 2][0..3].* = @splat(value) else pair[i % 2][3] = value;
        } else {
            pair[i % 2][channel] = value;
        }
    }

    // The first weight of each region is stored without its top bit.
    var regions: [16]u8 = undefined;
    var seen: [3]bool = @splat(false);
    var out: [16][4]u8 = undefined;
    for (&regions, &out, 0..) |*region, *texel, i| {
        region.* = @intCast(astc_codec.regionOf(seed, @intCast(i % 4), @intCast(i / 4), mode.regions, true));
        const short = !seen[region.*];
        seen[region.*] = true;
        var weights: [2]u32 = undefined;
        weights[0] = weightOf(bits.take(mode.weight_bits - @intFromBool(short)), mode.weight_bits);
        weights[1] = if (mode.dual) weightOf(bits.take(mode.weight_bits - @intFromBool(short)), mode.weight_bits) else weights[0];
        const pair = ends[region.*];
        for (texel, pair[0], pair[1], 0..) |*v, a, b, c| v.* = astc_codec.interpolate(a, b, weights[@intFromBool(c == second_plane)], false);
    }
    return out;
}

/// Expands a weight of `bits` bits to 0..64.
fn weightOf(value: u32, bits: u4) u32 {
    // Position of the ranges without trits or quints in the ASTC list.
    const range: usize = ([6]u8{ 0, 0, 2, 5, 8, 11 })[bits];
    return astc_codec.unquantizeWeight(range, @intCast(value));
}

/// Decodes UASTC blocks into `pixels`, which hold `width * height` RGBA8 texels.
pub fn decodeUastc(blocks: []const u8, width: u32, height: u32, pixels: []u8) Error!void {
    std.debug.assert(pixels.len == @as(usize, width) * height * 4);
    const columns = blockCount(width);
    const rows = blockCount(height);
    if (blocks.len < @as(u64, columns) * rows * 16) return error.InvalidTextureData;
    for (0..rows) |by| for (0..columns) |bx| {
        const texels = try decodeUastcBlock(blocks[(by * columns + bx) * 16 ..][0..16]);
        store(pixels, width, height, bx, by, &texels);
    };
}

test "UASTC blocks of every mode decode like the same block in ASTC" {
    // Checksums of the texels that astcenc gives for each block after it is written as ASTC. Mode 8 has one color.
    const cases = [_]struct { []const u8, u32 }{
        .{ "3131db13cbbe784670628e81c2ffd925", 0xda1b213d },
        .{ "35694eaa48521ecfbf464ac2f7a3a405", 0xbc7d91e7 },
        .{ "dd1a76e06c6a1cbd3a20d437b2f2a8b9", 0x21a1606b },
        .{ "83e66e7e6287b0d8ffcdd65dbd37cd0d", 0xf3e5573c },
        .{ "93aeedbeb8a90b637a3935f6f902d7ad", 0xbcea0cce },
        .{ "2be2c135b51eb72dac145d05a5cf01fb", 0x67d745b2 },
        .{ "1b6601896bb2e054f8d730d4b8a8e8f9", 0xbcfb02da },
        .{ "47f74ac0deaa94fa6efe307774f3b843", 0x82c749b1 },
        .{ "6f83373f11f5ae66fa5f91a051e35e98", 0xaa78632a },
        .{ "122e88a5b5bafe17b11a17e28c89056f", 0xbf5f9551 },
        .{ "5c2601386b4f50dc8051106050bd2aef", 0x7df88a37 },
        .{ "aeed80627fdddd4f54efdb3ae32d9482", 0xdedec43e },
        .{ "bf7702ebdbd306d64efbdf7f0378a042", 0x92dc7314 },
        .{ "ad5068804ffcbf90fe175183ebc15122", 0x28086010 },
        .{ "0591b99436c7047a7fd3aa824bbe270f", 0x089e94fe },
        .{ "950bddf548afb0c3304b1bb8f8681a71", 0xeb735399 },
        .{ "a5b46ff6469dab68ba5be1be3fe49647", 0x68531841 },
        .{ "197bb07a341fb2c7aed17ab98ffd4e73", 0x8459337d },
    };
    var modes: std.StaticBitSet(19) = .empty;
    modes.set(flat_mode);
    for (cases) |case| {
        var block: [16]u8 = undefined;
        _ = try std.fmt.hexToBytes(&block, case[0]);
        modes.set(uastc_mode_of[block[0] & 127]);
        const texels = try decodeUastcBlock(&block);
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], std.hash.Crc32.hash(std.mem.asBytes(&texels)));
    }
    try std.testing.expectEqual(@as(usize, 19), modes.count());

    var flat: [16]u8 = @splat(0);
    std.mem.writeInt(u128, &flat, 0x17 | @as(u128, 0x04030201) << 5, .little);
    try std.testing.expectEqual(@as([16][4]u8, @splat(.{ 1, 2, 3, 4 })), try decodeUastcBlock(&flat));
}

test "damaged UASTC blocks give texels or an error" {
    var random = std.Random.DefaultPrng.init(9);
    var refused: usize = 0;
    for (0..20_000) |_| {
        var block: [16]u8 = undefined;
        random.random().bytes(&block);
        _ = decodeUastcBlock(&block) catch {
            refused += 1;
        };
    }
    try std.testing.expect(refused > 0 and refused < 10_000);
}
