//! Self-contained PNG and baseline JPEG decoder for `gpu_3d` texture uploads.
//!
//! - PNG (`decodePng`): supports 8-bit non-interlaced PNGs (Grayscale, RGB,
//!   Palette/PLTE, Grayscale+Alpha, RGBA; `tRNS` for Grayscale, RGB and Palette)
//!   using `std.compress.flate` zlib decompression and scanline filters 0..4.
//! - JPEG (`decodeJpeg`): supports 8-bit baseline DCT (`SOF0`) in 1-channel
//!   Grayscale and 3-channel YCbCr (`4:4:4`, `4:2:2`, `4:4:0`, `4:2:0`) with
//!   8-bit/16-bit `DQT`, `DHT`, `DRI`/`RSTn`, `APPn`/`COM` skipping, and
//!   BT.601 YCbCr-to-RGBA8 conversion.
//! - `decodeImage`: dispatches PNG or JPEG by file signature.

const std = @import("std");

/// Maximum supported image width or height in pixels.
pub const MAX_IMAGE_DIM: u32 = 16_384;
/// Maximum decoded RGBA8 buffer size in bytes (256 MiB).
pub const MAX_DECODED_BYTES: usize = 256 * 1024 * 1024;

/// Tightly packed RGBA8 pixel buffer decoded from an image stream.
pub const DecodedImage = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    /// Releases the decoded pixel buffer allocated with `allocator`.
    pub fn deinit(self: DecodedImage, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
};

const png_signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ia: i32 = @intCast(a);
    const ib: i32 = @intCast(b);
    const ic: i32 = @intCast(c);
    const p = ia + ib - ic;
    const pa: u32 = @abs(p - ia);
    const pb: u32 = @abs(p - ib);
    const pc: u32 = @abs(p - ic);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Paeth-unfilters one scanline that has an upper neighbour, one pixel (`n` channels) at a time; used for
/// `n >= 2`, as one channel is not faster than the scalar loop. Channels are independent, so each step evaluates
/// `paethPredictor` for all of them at once; `p - a`, `p - b` and `p - c` are written as `b - c`, `a - c` and
/// `a + b - 2c`, which are the same values.
fn unfilterPaethRow(comptime n: usize, dst_row: []u8, filt_data: []const u8, prev_row: []const u8) void {
    const V = @Vector(n, i16);
    const Mask = @Vector(n, bool);
    var a: V = @splat(0); // left
    var c: V = @splat(0); // upper left
    var i: usize = 0;
    while (i < dst_row.len) : (i += n) {
        const b: V = @as(@Vector(n, u8), prev_row[i..][0..n].*);
        const pa = @abs(b - c);
        const pb = @abs(a - c);
        const pc = @abs(a + b - c - c);
        const pick_a: Mask = @select(bool, pa <= pb, pa <= pc, @as(Mask, @splat(false)));
        const pred = @select(i16, pick_a, a, @select(i16, pb <= pc, b, c));
        const x: V = @as(@Vector(n, u8), filt_data[i..][0..n].*);
        const out: @Vector(n, u8) = @truncate(@as(@Vector(n, u16), @bitCast(x + pred)));
        dst_row[i..][0..n].* = out;
        a = out;
        c = b;
    }
}

/// Reads one 16-bit big-endian `tRNS` color-key sample for an 8-bit image.
/// Returns null when the value exceeds the 8-bit range and therefore matches no pixel.
fn trnsSample8(sample: *const [2]u8) ?u8 {
    const v = std.mem.readInt(u16, sample, .big);
    return if (v <= 255) @intCast(v) else null;
}

/// Decodes a PNG byte stream into tightly packed RGBA8 pixels.
///
/// `tRNS` is honored for palette images (per-entry alpha) and as a single color key for
/// grayscale and truecolor images (matching pixels get alpha 0, all others 255).
pub fn decodePng(allocator: std.mem.Allocator, bytes: []const u8) !DecodedImage {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], &png_signature)) {
        return error.InvalidPngSignature;
    }

    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var ihdr_seen = false;
    var iend_seen = false;

    var palette: []const u8 = &.{};
    var trns: []const u8 = &.{};
    var idat_buf: std.ArrayList(u8) = .empty;
    defer idat_buf.deinit(allocator);

    while (pos + 12 <= bytes.len) {
        const chunk_len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const chunk_type = bytes[pos + 4 ..][0..4];
        const data_start = pos + 8;
        const data_end = data_start + @as(usize, chunk_len);
        if (data_end + 4 > bytes.len) return error.TruncatedPngChunk;
        const chunk_data = bytes[data_start..data_end];
        pos = data_end + 4;

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            if (chunk_data.len != 13) return error.InvalidPngHeader;
            width = std.mem.readInt(u32, chunk_data[0..4], .big);
            height = std.mem.readInt(u32, chunk_data[4..8], .big);
            bit_depth = chunk_data[8];
            color_type = chunk_data[9];
            const compression = chunk_data[10];
            const filter = chunk_data[11];
            const interlace = chunk_data[12];
            if (width == 0 or height == 0) return error.InvalidPngDimensions;
            if (width > MAX_IMAGE_DIM or height > MAX_IMAGE_DIM) return error.ImageTooLarge;
            if (bit_depth != 8) return error.UnsupportedPngBitDepth;
            if (compression != 0 or filter != 0 or interlace != 0) return error.UnsupportedPngFormat;
            ihdr_seen = true;
        } else if (std.mem.eql(u8, chunk_type, "PLTE")) {
            palette = chunk_data;
        } else if (std.mem.eql(u8, chunk_type, "tRNS")) {
            trns = chunk_data;
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            try idat_buf.appendSlice(allocator, chunk_data);
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            iend_seen = true;
            break;
        }
    }

    if (!ihdr_seen or !iend_seen or idat_buf.items.len == 0) {
        return error.InvalidPngStructure;
    }

    const bpp: usize = switch (color_type) {
        0 => 1, // Grayscale
        2 => 3, // RGB
        3 => 1, // Indexed
        4 => 2, // Grayscale + Alpha
        6 => 4, // RGBA
        else => return error.UnsupportedPngColorType,
    };

    const stride = std.math.mul(usize, @as(usize, width), bpp) catch return error.ImageTooLarge;
    const row_len = std.math.add(usize, 1, stride) catch return error.ImageTooLarge;
    const expected_raw_len = std.math.mul(usize, @as(usize, height), row_len) catch return error.ImageTooLarge;
    const pixel_count = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return error.ImageTooLarge;
    const rgba_len = std.math.mul(usize, pixel_count, 4) catch return error.ImageTooLarge;
    if (rgba_len > MAX_DECODED_BYTES or expected_raw_len > MAX_DECODED_BYTES + MAX_IMAGE_DIM) {
        return error.ImageTooLarge;
    }

    var reader: std.Io.Reader = .fixed(idat_buf.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp: std.compress.flate.Decompress = .init(&reader, .zlib, &window);

    const raw = try allocator.alloc(u8, expected_raw_len);
    defer allocator.free(raw);
    try decomp.reader.readSliceAll(raw);

    const unfilt_len = std.math.mul(usize, @as(usize, height), stride) catch return error.ImageTooLarge;
    const unfilt = try allocator.alloc(u8, unfilt_len);
    defer allocator.free(unfilt);

    for (0..height) |y| {
        const src_row = raw[y * (1 + stride) ..][0 .. 1 + stride];
        const filter_type = src_row[0];
        const filt_data = src_row[1..];
        const dst_row = unfilt[y * stride ..][0..stride];
        const prev_row: ?[]const u8 = if (y > 0) unfilt[(y - 1) * stride ..][0..stride] else null;

        // The filter type is constant per scanline, so dispatch once per row; the first `bpp`
        // bytes have no left neighbour (a = c = 0) and row 0 has no upper neighbour (b = c = 0).
        switch (filter_type) {
            0 => @memcpy(dst_row, filt_data),
            1 => {
                @memcpy(dst_row[0..bpp], filt_data[0..bpp]);
                for (bpp..stride) |i| dst_row[i] = filt_data[i] +% dst_row[i - bpp];
            },
            2 => if (prev_row) |pr| {
                for (0..stride) |i| dst_row[i] = filt_data[i] +% pr[i];
            } else @memcpy(dst_row, filt_data),
            3 => if (prev_row) |pr| {
                for (0..bpp) |i| dst_row[i] = filt_data[i] +% (pr[i] >> 1);
                for (bpp..stride) |i| {
                    dst_row[i] = filt_data[i] +% @as(u8, @intCast((@as(u16, dst_row[i - bpp]) + @as(u16, pr[i])) >> 1));
                }
            } else {
                @memcpy(dst_row[0..bpp], filt_data[0..bpp]);
                for (bpp..stride) |i| dst_row[i] = filt_data[i] +% (dst_row[i - bpp] >> 1);
            },
            4 => if (prev_row) |pr| switch (bpp) {
                inline 2...4 => |n| unfilterPaethRow(n, dst_row, filt_data, pr),
                else => {
                    for (0..bpp) |i| dst_row[i] = filt_data[i] +% paethPredictor(0, pr[i], 0);
                    for (bpp..stride) |i| {
                        dst_row[i] = filt_data[i] +% paethPredictor(dst_row[i - bpp], pr[i], pr[i - bpp]);
                    }
                },
            } else {
                for (0..bpp) |i| dst_row[i] = filt_data[i] +% paethPredictor(0, 0, 0);
                for (bpp..stride) |i| dst_row[i] = filt_data[i] +% paethPredictor(dst_row[i - bpp], 0, 0);
            },
            else => return error.InvalidPngFilter,
        }
    }

    const rgba = try allocator.alloc(u8, rgba_len);
    errdefer allocator.free(rgba);
    switch (color_type) {
        0 => {
            // tRNS for grayscale is one 16-bit color key; pixels equal to it become fully transparent.
            // A key above 255 cannot match an 8-bit sample, and a malformed chunk is ignored.
            const key: ?u8 = if (trns.len == 2) trnsSample8(trns[0..2]) else null;
            for (0..pixel_count) |i| {
                const g = unfilt[i];
                rgba[i * 4 + 0] = g;
                rgba[i * 4 + 1] = g;
                rgba[i * 4 + 2] = g;
                rgba[i * 4 + 3] = if (key != null and g == key.?) 0 else 255;
            }
        },
        2 => {
            // tRNS for truecolor is one 16-bit-per-channel RGB color key (6 bytes).
            const key: ?[3]u8 = if (trns.len == 6) blk: {
                const r = trnsSample8(trns[0..2]) orelse break :blk null;
                const g = trnsSample8(trns[2..4]) orelse break :blk null;
                const b = trnsSample8(trns[4..6]) orelse break :blk null;
                break :blk .{ r, g, b };
            } else null;
            for (0..pixel_count) |i| {
                const px = unfilt[i * 3 ..][0..3];
                rgba[i * 4 + 0] = px[0];
                rgba[i * 4 + 1] = px[1];
                rgba[i * 4 + 2] = px[2];
                rgba[i * 4 + 3] = if (key != null and std.mem.eql(u8, px, &key.?)) 0 else 255;
            }
        },
        3 => {
            for (0..pixel_count) |i| {
                const idx: usize = unfilt[i];
                if (idx * 3 + 2 >= palette.len) return error.InvalidPngPaletteIndex;
                rgba[i * 4 + 0] = palette[idx * 3 + 0];
                rgba[i * 4 + 1] = palette[idx * 3 + 1];
                rgba[i * 4 + 2] = palette[idx * 3 + 2];
                rgba[i * 4 + 3] = if (idx < trns.len) trns[idx] else 255;
            }
        },
        4 => {
            for (0..pixel_count) |i| {
                const g = unfilt[i * 2 + 0];
                rgba[i * 4 + 0] = g;
                rgba[i * 4 + 1] = g;
                rgba[i * 4 + 2] = g;
                rgba[i * 4 + 3] = unfilt[i * 2 + 1];
            }
        },
        6 => {
            @memcpy(rgba, unfilt);
        },
        else => unreachable,
    }

    return .{
        .width = width,
        .height = height,
        .pixels = rgba,
    };
}

const zigzag_to_natural = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const idct_basis: [4][8]f32 = blk: {
    @setEvalBranchQuota(4000);
    var table: [4][8]f32 = undefined;
    for (0..4) |x| {
        for (0..8) |u| {
            const c: f64 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
            const angle = @as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0;
            table[x][u] = @floatCast(0.5 * c * @cos(angle));
        }
    }
    break :blk table;
};

fn idct1d(in: [8]f32, out: *[8]f32) void {
    inline for (0..4) |x| {
        const even = in[0] * idct_basis[x][0] +
            in[2] * idct_basis[x][2] +
            in[4] * idct_basis[x][4] +
            in[6] * idct_basis[x][6];
        const odd = in[1] * idct_basis[x][1] +
            in[3] * idct_basis[x][3] +
            in[5] * idct_basis[x][5] +
            in[7] * idct_basis[x][7];
        out[x] = even + odd;
        out[7 - x] = even - odd;
    }
}

fn idct8x8(coeffs: *const [64]i32, has_ac: bool, out_pixels: *[64]u8) void {
    if (!has_ac) {
        const dc: f32 = @floatFromInt(coeffs[0]);
        const val = std.math.clamp(dc * 0.125 + 128.5, 0.0, 255.0);
        const byte: u8 = @intFromFloat(@floor(val));
        @memset(out_pixels, byte);
        return;
    }

    var stage1: [8][8]f32 = undefined;
    for (0..8) |row| {
        var row_in: [8]f32 = undefined;
        for (0..8) |col| {
            row_in[col] = @floatFromInt(coeffs[row * 8 + col]);
        }
        idct1d(row_in, &stage1[row]);
    }

    for (0..8) |col| {
        var col_in: [8]f32 = undefined;
        for (0..8) |row| {
            col_in[row] = stage1[row][col];
        }
        var col_out: [8]f32 = undefined;
        idct1d(col_in, &col_out);
        for (0..8) |row| {
            const clamped = std.math.clamp(col_out[row] + 128.5, 0.0, 255.0);
            out_pixels[row * 8 + col] = @intFromFloat(@floor(clamped));
        }
    }
}

const JpegBitReader = struct {
    bytes: []const u8,
    pos: usize,
    /// Buffered entropy-coded bits; the next bit to consume is bit `nbits - 1`.
    acc: u64 = 0,
    nbits: u7 = 0,
    /// Why buffering stopped before the data a caller needs (reported only once those bits are needed).
    stop: Stop = .none,

    const Stop = enum { none, truncated, marker };

    /// Buffers whole bytes (unstuffing `0xFF 0x00`) until 57+ bits are held or a marker/end is reached.
    /// `pos` always points at the first byte not yet buffered.
    fn refill(self: *JpegBitReader) void {
        while (self.nbits <= 56 and self.stop == .none) {
            if (self.pos >= self.bytes.len) {
                self.stop = .truncated;
                return;
            }
            const b = self.bytes[self.pos];
            if (b == 0xFF) {
                // JPEG byte stuffing: 0xFF 0x00 encodes a literal 0xFF data byte; anything else is a marker.
                if (self.pos + 1 >= self.bytes.len) {
                    self.stop = .truncated;
                    return;
                }
                if (self.bytes[self.pos + 1] != 0x00) {
                    self.stop = .marker;
                    return;
                }
                self.pos += 2;
            } else {
                self.pos += 1;
            }
            self.acc = (self.acc << 8) | b;
            self.nbits += 8;
        }
    }

    fn stopError(self: *const JpegBitReader) anyerror {
        return switch (self.stop) {
            .truncated => error.TruncatedJpeg,
            .marker, .none => error.InvalidJpegEntropyData,
        };
    }

    /// Returns the next 16 bits (zero-padded past a marker/end) and how many of them are real.
    inline fn peek16(self: *JpegBitReader) struct { bits: u16, avail: u7 } {
        if (self.nbits < 16) self.refill();
        if (self.nbits >= 16) {
            return .{ .bits = @truncate(self.acc >> @as(u6, @intCast(self.nbits - 16))), .avail = self.nbits };
        }
        return .{ .bits = @truncate(self.acc << @as(u6, @intCast(16 - self.nbits))), .avail = self.nbits };
    }

    inline fn consume(self: *JpegBitReader, count: u7) void {
        self.nbits -= count;
    }

    fn readBits(self: *JpegBitReader, count: u4) !u16 {
        if (count == 0) return 0;
        if (self.nbits < count) {
            self.refill();
            if (self.nbits < count) return self.stopError();
        }
        self.nbits -= count;
        const mask: u64 = (@as(u64, 1) << count) - 1;
        return @intCast((self.acc >> @as(u6, @intCast(self.nbits))) & mask);
    }

    /// Fails like a byte-at-a-time reader would if whole buffered bytes of entropy data were never consumed.
    fn checkNoUnusedBytes(self: *const JpegBitReader) !void {
        if (self.nbits >= 8) return error.InvalidJpegMarker;
    }

    fn consumeRestartMarker(self: *JpegBitReader, expected_rst_index: u3) !void {
        // Drop remaining padding bits in the current entropy byte before reading RSTn.
        try self.checkNoUnusedBytes();
        self.acc = 0;
        self.nbits = 0;
        self.stop = .none;

        if (self.pos >= self.bytes.len) return error.TruncatedJpeg;
        if (self.bytes[self.pos] != 0xFF) return error.InvalidJpegMarker;
        while (self.pos < self.bytes.len and self.bytes[self.pos] == 0xFF) : (self.pos += 1) {}
        if (self.pos >= self.bytes.len) return error.TruncatedJpeg;
        const marker = self.bytes[self.pos];
        self.pos += 1;
        if (marker < 0xD0 or marker > 0xD7) return error.InvalidJpegMarker;
        if (marker != @as(u8, 0xD0) + expected_rst_index) return error.InvalidJpegMarker;
    }
};

const huffman_lookup_bits = 9;

const JpegHuffmanTable = struct {
    defined: bool = false,
    /// Direct decode for codes up to `huffman_lookup_bits` long, indexed by the next bits (`len == 0`: use the slow path).
    lookup: [1 << huffman_lookup_bits]Lookup = @splat(.{}),
    num_syms: usize = 0,
    vals: [256]u8 = @splat(0),
    mincode: [17]i32 = @splat(0),
    maxcode: [17]i32 = @splat(-1),
    valptr: [17]usize = @splat(0),

    const Lookup = struct {
        len: u7 = 0,
        symbol: u8 = 0,
    };

    fn build(counts: *const [16]u8, symbols: []const u8) !JpegHuffmanTable {
        var tbl = JpegHuffmanTable{
            .defined = true,
            .num_syms = symbols.len,
        };
        @memcpy(tbl.vals[0..symbols.len], symbols);

        var huffsize: [257]u8 = undefined;
        var k: usize = 0;
        for (counts, 0..) |count, i| {
            const bit_len: u8 = @intCast(i + 1);
            if (k + count > 256) return error.InvalidHuffmanTable;
            for (0..count) |_| {
                huffsize[k] = bit_len;
                k += 1;
            }
        }
        huffsize[k] = 0;
        if (k != symbols.len) return error.InvalidHuffmanTable;

        var huffcode: [256]u32 = undefined;
        var code: u32 = 0;
        var si: u8 = huffsize[0];
        k = 0;
        while (k < tbl.num_syms) {
            while (k < tbl.num_syms and huffsize[k] == si) {
                if (code >= (@as(u32, 1) << @as(u5, @intCast(si)))) return error.InvalidHuffmanTable;
                huffcode[k] = code;
                code += 1;
                k += 1;
            }
            if (k < tbl.num_syms) {
                while (si < huffsize[k]) {
                    code <<= 1;
                    si += 1;
                    if (si > 16) return error.InvalidHuffmanTable;
                }
            }
        }

        var j: usize = 0;
        for (1..17) |len| {
            const count = counts[len - 1];
            if (count != 0) {
                tbl.valptr[len] = j;
                tbl.mincode[len] = @intCast(huffcode[j]);
                j += count - 1;
                tbl.maxcode[len] = @intCast(huffcode[j]);
                j += 1;
            } else {
                tbl.maxcode[len] = -1;
            }
        }

        for (&tbl.lookup, 0..) |*entry, bits| {
            for (1..huffman_lookup_bits + 1) |len| {
                const prefix: i32 = @intCast(bits >> @as(u4, @intCast(huffman_lookup_bits - len)));
                if (prefix > tbl.maxcode[len]) continue;
                if (prefix >= tbl.mincode[len]) {
                    const idx = tbl.valptr[len] + @as(usize, @intCast(prefix - tbl.mincode[len]));
                    if (idx < tbl.num_syms) entry.* = .{ .len = @intCast(len), .symbol = tbl.vals[idx] };
                }
                break;
            }
        }
        return tbl;
    }

    fn decode(self: *const JpegHuffmanTable, reader: *JpegBitReader) !u8 {
        const peeked = reader.peek16();
        const fast = self.lookup[peeked.bits >> (16 - huffman_lookup_bits)];
        if (fast.len != 0) {
            if (fast.len > peeked.avail) return reader.stopError();
            reader.consume(fast.len);
            return fast.symbol;
        }

        // Canonical search: the shortest length whose prefix does not exceed `maxcode`.
        var len: u7 = 1;
        while (len <= 16) : (len += 1) {
            const code: i32 = @intCast(peeked.bits >> @as(u4, @intCast(16 - len)));
            if (code <= self.maxcode[len]) break;
        }
        if (len > 16) {
            if (peeked.avail < 16) return reader.stopError();
            return error.InvalidHuffmanCode;
        }
        if (len > peeked.avail) return reader.stopError();
        const code: i32 = @intCast(peeked.bits >> @as(u4, @intCast(16 - len)));
        if (code < self.mincode[len]) return error.InvalidHuffmanCode;
        const idx = self.valptr[len] + @as(usize, @intCast(code - self.mincode[len]));
        if (idx >= self.num_syms) return error.InvalidHuffmanCode;
        reader.consume(len);
        return self.vals[idx];
    }
};

fn receiveExtend(reader: *JpegBitReader, ssss: u4) !i32 {
    if (ssss == 0) return 0;
    const v: i32 = @intCast(try reader.readBits(ssss));
    const vt: i32 = @as(i32, 1) << @as(u5, ssss - 1);
    if (v < vt) {
        return v - (@as(i32, 1) << @as(u5, ssss)) + 1;
    }
    return v;
}

fn readJpegSegment(bytes: []const u8, pos: *usize) ![]const u8 {
    if (pos.* + 2 > bytes.len) return error.TruncatedJpeg;
    const seg_len = std.mem.readInt(u16, bytes[pos.*..][0..2], .big);
    if (seg_len < 2) return error.InvalidJpegMarker;
    const end = std.math.add(usize, pos.*, seg_len) catch return error.TruncatedJpeg;
    if (end > bytes.len) return error.TruncatedJpeg;
    const body = bytes[pos.* + 2 .. end];
    pos.* = end;
    return body;
}

/// Decodes an 8-bit baseline DCT JPEG byte stream (`SOF0`) into tightly packed RGBA8 pixels.
/// Supports 1-channel Grayscale and 3-channel YCbCr (`4:4:4`, `4:2:2`, `4:4:0`, `4:2:0`) with
/// 8-bit/16-bit `DQT`, `DHT`, `DRI`/`RSTn`, `APPn`/`COM` skipping, and `0xFF 0x00` byte-stuffing.
pub fn decodeJpeg(allocator: std.mem.Allocator, bytes: []const u8) !DecodedImage {
    if (bytes.len < 2 or bytes[0] != 0xFF or bytes[1] != 0xD8) {
        return error.InvalidJpegSignature;
    }

    const QuantTable = struct {
        defined: bool = false,
        values: [64]u16 = @splat(0),
    };
    const FrameComponent = struct {
        id: u8 = 0,
        h_samp: u8 = 1,
        v_samp: u8 = 1,
        tq: u8 = 0,
    };

    var quant_tables: [4]QuantTable = @splat(.{});
    var huff_dc: [4]JpegHuffmanTable = @splat(.{});
    var huff_ac: [4]JpegHuffmanTable = @splat(.{});
    var restart_interval: u16 = 0;

    var width: u32 = 0;
    var height: u32 = 0;
    var num_components: usize = 0;
    var components: [3]FrameComponent = @splat(.{});
    var max_h: u8 = 1;
    var max_v: u8 = 1;

    var sof_seen = false;
    var sos_seen = false;
    var eoi_seen = false;
    var rgba_out: ?[]u8 = null;
    errdefer if (rgba_out) |buf| allocator.free(buf);

    var pos: usize = 2;
    while (pos < bytes.len) {
        if (bytes[pos] != 0xFF) return error.InvalidJpegMarker;
        while (pos < bytes.len and bytes[pos] == 0xFF) : (pos += 1) {}
        if (pos >= bytes.len) return error.TruncatedJpeg;
        const marker = bytes[pos];
        pos += 1;

        switch (marker) {
            0xD9 => {
                eoi_seen = true;
                break;
            },
            0xE0...0xEF, 0xFE => {
                _ = try readJpegSegment(bytes, &pos);
            },
            0xDB => {
                const seg = try readJpegSegment(bytes, &pos);
                if (seg.len == 0) return error.InvalidQuantizationTable;
                var off: usize = 0;
                while (off < seg.len) {
                    const pq_tq = seg[off];
                    off += 1;
                    const pq = pq_tq >> 4;
                    const tq = pq_tq & 0x0F;
                    if (tq >= 4) return error.InvalidQuantizationTable;
                    if (pq == 0) {
                        if (off + 64 > seg.len) return error.InvalidQuantizationTable;
                        for (0..64) |i| {
                            quant_tables[tq].values[i] = seg[off + i];
                        }
                        off += 64;
                    } else if (pq == 1) {
                        if (off + 128 > seg.len) return error.InvalidQuantizationTable;
                        for (0..64) |i| {
                            quant_tables[tq].values[i] = std.mem.readInt(u16, seg[off + i * 2 ..][0..2], .big);
                        }
                        off += 128;
                    } else {
                        return error.InvalidQuantizationTable;
                    }
                    quant_tables[tq].defined = true;
                }
            },
            0xC4 => {
                const seg = try readJpegSegment(bytes, &pos);
                if (seg.len == 0) return error.InvalidHuffmanTable;
                var off: usize = 0;
                while (off < seg.len) {
                    if (off + 17 > seg.len) return error.InvalidHuffmanTable;
                    const tc_th = seg[off];
                    off += 1;
                    const tc = tc_th >> 4;
                    const th = tc_th & 0x0F;
                    if (tc > 1 or th >= 4) return error.InvalidHuffmanTable;
                    const counts = seg[off..][0..16];
                    off += 16;

                    var sym_count: usize = 0;
                    for (counts) |c| sym_count += c;
                    if (sym_count > 256 or off + sym_count > seg.len) return error.InvalidHuffmanTable;

                    const tbl = try JpegHuffmanTable.build(counts, seg[off .. off + sym_count]);
                    off += sym_count;
                    if (tc == 0) {
                        huff_dc[th] = tbl;
                    } else {
                        huff_ac[th] = tbl;
                    }
                }
            },
            0xDD => {
                const seg = try readJpegSegment(bytes, &pos);
                if (seg.len != 2) return error.InvalidJpegMarker;
                restart_interval = std.mem.readInt(u16, seg[0..2], .big);
            },
            0xC0 => {
                if (sof_seen) return error.InvalidJpegStructure;
                const seg = try readJpegSegment(bytes, &pos);
                if (seg.len < 6) return error.InvalidJpegStructure;
                const precision = seg[0];
                if (precision != 8) return error.UnsupportedJpegPrecision;

                height = std.mem.readInt(u16, seg[1..3], .big);
                width = std.mem.readInt(u16, seg[3..5], .big);
                if (width == 0 or height == 0) return error.InvalidJpegDimensions;
                if (width > MAX_IMAGE_DIM or height > MAX_IMAGE_DIM) return error.ImageTooLarge;
                const pixel_count = std.math.mul(usize, width, height) catch return error.ImageTooLarge;
                const rgba_len = std.math.mul(usize, pixel_count, 4) catch return error.ImageTooLarge;
                if (rgba_len > MAX_DECODED_BYTES) return error.ImageTooLarge;

                const nf = seg[5];
                if (nf != 1 and nf != 3) return error.UnsupportedJpegChannels;
                if (seg.len != 6 + @as(usize, nf) * 3) return error.InvalidJpegStructure;
                num_components = nf;

                var total_mcu_blocks: usize = 0;
                max_h = 1;
                max_v = 1;
                for (0..num_components) |ci| {
                    const id = seg[6 + ci * 3 + 0];
                    const hv = seg[6 + ci * 3 + 1];
                    const tq = seg[6 + ci * 3 + 2];
                    const h_samp = hv >> 4;
                    const v_samp = hv & 0x0F;
                    if (h_samp == 0 or h_samp > 4 or v_samp == 0 or v_samp > 4 or tq >= 4) {
                        return error.InvalidJpegStructure;
                    }
                    for (0..ci) |prev| {
                        if (components[prev].id == id) return error.InvalidJpegStructure;
                    }
                    components[ci] = .{
                        .id = id,
                        .h_samp = h_samp,
                        .v_samp = v_samp,
                        .tq = tq,
                    };
                    max_h = @max(max_h, h_samp);
                    max_v = @max(max_v, v_samp);
                    total_mcu_blocks += @as(usize, h_samp) * @as(usize, v_samp);
                }

                if (num_components == 1) {
                    // Single-component scans are non-interleaved (one 8x8 block per MCU).
                    components[0].h_samp = 1;
                    components[0].v_samp = 1;
                    max_h = 1;
                    max_v = 1;
                } else {
                    if (total_mcu_blocks > 10) return error.UnsupportedJpegSampling;
                    for (0..num_components) |ci| {
                        if ((max_h % components[ci].h_samp) != 0 or (max_v % components[ci].v_samp) != 0) {
                            return error.UnsupportedJpegSampling;
                        }
                    }
                }
                sof_seen = true;
            },
            0xC2, 0xC6, 0xCA, 0xCE => return error.UnsupportedProgressiveJpeg,
            0xC1, 0xC3, 0xC5, 0xC7, 0xC9, 0xCB, 0xCD, 0xCF, 0xCC, 0xDC, 0xDE, 0xDF => {
                return error.UnsupportedJpegFormat;
            },
            0xDA => {
                if (!sof_seen or sos_seen) return error.InvalidJpegStructure;
                const seg = try readJpegSegment(bytes, &pos);
                if (seg.len < 4) return error.InvalidJpegStructure;
                const ns = seg[0];
                if (ns != num_components or seg.len != 4 + @as(usize, ns) * 2) {
                    return error.UnsupportedJpegScan;
                }

                var scan_to_comp: [3]usize = undefined;
                var scan_td: [3]u8 = undefined;
                var scan_ta: [3]u8 = undefined;
                var seen_comp: [3]bool = @splat(false);

                for (0..ns) |si| {
                    const cs = seg[1 + si * 2];
                    const td_ta = seg[1 + si * 2 + 1];
                    const td = td_ta >> 4;
                    const ta = td_ta & 0x0F;
                    if (td >= 4 or ta >= 4 or !huff_dc[td].defined or !huff_ac[ta].defined) {
                        return error.InvalidHuffmanTable;
                    }
                    var matched: ?usize = null;
                    for (0..num_components) |ci| {
                        if (components[ci].id == cs) {
                            matched = ci;
                            break;
                        }
                    }
                    const comp_idx = matched orelse return error.InvalidJpegStructure;
                    if (seen_comp[comp_idx]) return error.InvalidJpegStructure;
                    if (!quant_tables[components[comp_idx].tq].defined) return error.InvalidQuantizationTable;
                    seen_comp[comp_idx] = true;
                    scan_to_comp[si] = comp_idx;
                    scan_td[si] = td;
                    scan_ta[si] = ta;
                }

                const ss = seg[1 + @as(usize, ns) * 2];
                const se = seg[1 + @as(usize, ns) * 2 + 1];
                const ah_al = seg[1 + @as(usize, ns) * 2 + 2];
                if (ss != 0 or se != 63 or ah_al != 0) {
                    return error.UnsupportedProgressiveJpeg;
                }

                const rgba_len: usize = @as(usize, width) * @as(usize, height) * 4;
                const rgba = try allocator.alloc(u8, rgba_len);
                rgba_out = rgba;

                const mcu_w: usize = @as(usize, max_h) * 8;
                const mcu_h: usize = @as(usize, max_v) * 8;
                const mcus_x: usize = (@as(usize, width) + mcu_w - 1) / mcu_w;
                const mcus_y: usize = (@as(usize, height) + mcu_h - 1) / mcu_h;
                const total_mcus: usize = mcus_x * mcus_y;

                var reader = JpegBitReader{ .bytes = bytes, .pos = pos };
                var dc_pred: [3]i32 = @splat(0);
                var mcu_idx: usize = 0;
                var rst_count: usize = 0;

                // Up to 4x4 blocks per component per MCU, capped at 10 total across components.
                var comp_blocks: [3][10][64]u8 = undefined;

                // Offset of the sample that covers MCU pixel (px, py) in a component's flattened blocks:
                // `sample_row_off[c][py] + sample_col_off[c][px]` = (block row * h_samp + block col) * 64 + in-block offset.
                // The sampling factors are fixed for the frame, so this replaces per-pixel divisions.
                var sample_row_off: [3][32]u16 = undefined;
                var sample_col_off: [3][32]u16 = undefined;
                if (num_components == 3) {
                    for (0..3) |c| {
                        const sx = max_h / components[c].h_samp;
                        const sy = max_v / components[c].v_samp;
                        for (0..mcu_h) |py| {
                            const cy = py / sy;
                            sample_row_off[c][py] = @intCast((cy >> 3) * @as(usize, components[c].h_samp) * 64 + (cy & 7) * 8);
                        }
                        for (0..mcu_w) |px| {
                            const cx = px / sx;
                            sample_col_off[c][px] = @intCast((cx >> 3) * 64 + (cx & 7));
                        }
                    }
                }

                for (0..mcus_y) |my| {
                    for (0..mcus_x) |mx| {
                        for (0..ns) |si| {
                            const ci = scan_to_comp[si];
                            const comp = components[ci];
                            const qt = &quant_tables[comp.tq].values;
                            const dc_tbl = &huff_dc[scan_td[si]];
                            const ac_tbl = &huff_ac[scan_ta[si]];
                            const block_count: usize = @as(usize, comp.h_samp) * @as(usize, comp.v_samp);

                            for (0..block_count) |bi| {
                                var coeffs: [64]i32 = @splat(0);
                                var has_ac = false;

                                const dc_cat = try dc_tbl.decode(&reader);
                                if (dc_cat > 15) return error.InvalidJpegEntropyData;
                                const dc_diff = try receiveExtend(&reader, @intCast(dc_cat));
                                dc_pred[ci] = dc_pred[ci] +% dc_diff;
                                const dc_val_i64 = @as(i64, dc_pred[ci]) * @as(i64, qt[0]);
                                coeffs[0] = @intCast(std.math.clamp(dc_val_i64, std.math.minInt(i32), std.math.maxInt(i32)));

                                var k: usize = 1;
                                while (k < 64) {
                                    const rs = try ac_tbl.decode(&reader);
                                    const rrrr = rs >> 4;
                                    const ssss = rs & 0x0F;
                                    if (ssss == 0) {
                                        if (rrrr == 15) {
                                            if (k + 16 > 64) return error.InvalidJpegEntropyData;
                                            k += 16;
                                            continue;
                                        }
                                        if (rrrr == 0) break;
                                        return error.InvalidJpegEntropyData;
                                    }
                                    k += rrrr;
                                    if (k >= 64) return error.InvalidJpegEntropyData;
                                    const ac_val = try receiveExtend(&reader, @intCast(ssss));
                                    const dequant = @as(i64, ac_val) * @as(i64, qt[k]);
                                    coeffs[zigzag_to_natural[k]] = @intCast(std.math.clamp(dequant, std.math.minInt(i32), std.math.maxInt(i32)));
                                    if (dequant != 0) has_ac = true;
                                    k += 1;
                                }

                                idct8x8(&coeffs, has_ac, &comp_blocks[ci][bi]);
                            }
                        }

                        const base_x = mx * mcu_w;
                        const base_y = my * mcu_h;
                        const valid_w = @min(mcu_w, @as(usize, width) - base_x);
                        const valid_h = @min(mcu_h, @as(usize, height) - base_y);

                        if (num_components == 1) {
                            for (0..valid_h) |py| {
                                const row_off = (base_y + py) * @as(usize, width) + base_x;
                                for (0..valid_w) |px| {
                                    const y_sample = comp_blocks[0][0][py * 8 + px];
                                    const dst = (row_off + px) * 4;
                                    rgba[dst + 0] = y_sample;
                                    rgba[dst + 1] = y_sample;
                                    rgba[dst + 2] = y_sample;
                                    rgba[dst + 3] = 255;
                                }
                            }
                        } else {
                            const y_blocks: *const [10 * 64]u8 = @ptrCast(&comp_blocks[0]);
                            const cb_blocks: *const [10 * 64]u8 = @ptrCast(&comp_blocks[1]);
                            const cr_blocks: *const [10 * 64]u8 = @ptrCast(&comp_blocks[2]);

                            for (0..valid_h) |py| {
                                const row_off = (base_y + py) * @as(usize, width) + base_x;
                                const ry: usize = sample_row_off[0][py];
                                const rcb: usize = sample_row_off[1][py];
                                const rcr: usize = sample_row_off[2][py];

                                for (0..valid_w) |px| {
                                    const y_s = y_blocks[ry + sample_col_off[0][px]];
                                    const cb_s = cb_blocks[rcb + sample_col_off[1][px]];
                                    const cr_s = cr_blocks[rcr + sample_col_off[2][px]];

                                    const yf: f32 = @floatFromInt(y_s);
                                    const cbf: f32 = @as(f32, @floatFromInt(cb_s)) - 128.0;
                                    const crf: f32 = @as(f32, @floatFromInt(cr_s)) - 128.0;

                                    const r: u8 = @intFromFloat(@floor(std.math.clamp(yf + 1.402 * crf + 0.5, 0.0, 255.0)));
                                    const g: u8 = @intFromFloat(@floor(std.math.clamp(yf - 0.344136 * cbf - 0.714136 * crf + 0.5, 0.0, 255.0)));
                                    const b: u8 = @intFromFloat(@floor(std.math.clamp(yf + 1.772 * cbf + 0.5, 0.0, 255.0)));

                                    const dst = (row_off + px) * 4;
                                    rgba[dst + 0] = r;
                                    rgba[dst + 1] = g;
                                    rgba[dst + 2] = b;
                                    rgba[dst + 3] = 255;
                                }
                            }
                        }

                        mcu_idx += 1;
                        if (restart_interval != 0 and mcu_idx < total_mcus and (mcu_idx % restart_interval) == 0) {
                            try reader.consumeRestartMarker(@intCast(rst_count & 7));
                            rst_count += 1;
                            dc_pred = @splat(0);
                        }
                    }
                }

                try reader.checkNoUnusedBytes();
                pos = reader.pos;
                sos_seen = true;
            },
            else => return error.InvalidJpegMarker,
        }
    }

    if (!eoi_seen) return error.TruncatedJpeg;
    if (!sof_seen or !sos_seen) return error.InvalidJpegStructure;

    const pixels = rgba_out orelse return error.InvalidJpegStructure;
    rgba_out = null;
    return .{
        .width = width,
        .height = height,
        .pixels = pixels,
    };
}

/// Decodes a PNG or baseline JPEG byte stream into tightly packed RGBA8 pixels.
pub fn decodeImage(allocator: std.mem.Allocator, bytes: []const u8) !DecodedImage {
    if (bytes.len >= png_signature.len and std.mem.eql(u8, bytes[0..png_signature.len], &png_signature)) {
        return decodePng(allocator, bytes);
    }
    if (bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] == 0xD8) {
        return decodeJpeg(allocator, bytes);
    }
    return error.UnsupportedImageFormat;
}

test "decodePng decodes 2x2 RGBA PNG" {
    const raw_scanlines = [_]u8{
        0, 255, 0, 0,   255, 0,   255, 0,   255,
        0, 0,   0, 255, 255, 255, 255, 255, 255,
    };
    const adler = std.hash.Adler32.hash(&raw_scanlines);
    const zlib_payload = [_]u8{
        0x78, 0x01, // zlib header
        0x01, // BFINAL=1, BTYPE=00 (stored)
        0x12, 0x00, // LEN = 18
        0xed, 0xff, // NLEN = ~18
    } ++ raw_scanlines ++ [_]u8{
        @intCast((adler >> 24) & 0xff),
        @intCast((adler >> 16) & 0xff),
        @intCast((adler >> 8) & 0xff),
        @intCast(adler & 0xff),
    };

    const ihdr_data = [_]u8{
        0, 0, 0, 2, // width = 2
        0, 0, 0, 2, // height = 2
        8, // bit_depth = 8
        6, // color_type = RGBA
        0, // compression
        0, // filter
        0, // interlace
    };

    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(std.testing.allocator);
    try png.appendSlice(std.testing.allocator, &png_signature);

    // IHDR
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 13 });
    try png.appendSlice(std.testing.allocator, "IHDR");
    try png.appendSlice(std.testing.allocator, &ihdr_data);
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    // IDAT
    var idat_len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &idat_len_be, @intCast(zlib_payload.len), .big);
    try png.appendSlice(std.testing.allocator, &idat_len_be);
    try png.appendSlice(std.testing.allocator, "IDAT");
    try png.appendSlice(std.testing.allocator, &zlib_payload);
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    // IEND
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });
    try png.appendSlice(std.testing.allocator, "IEND");
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    const decoded = try decodePng(std.testing.allocator, png.items);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 2), decoded.width);
    try std.testing.expectEqual(@as(u32, 2), decoded.height);
    try std.testing.expectEqualSlices(u8, &[_]u8{
        255, 0, 0,   255, 0,   255, 0,   255,
        0,   0, 255, 255, 255, 255, 255, 255,
    }, decoded.pixels);
}

test "decodePng rejects malformed IHDR with 0x7FFF_FFFF x 0x7FFF_FFFF dimensions" {
    const ihdr_data = [_]u8{
        0x7F, 0xFF, 0xFF, 0xFF, // width = 0x7FFF_FFFF
        0x7F, 0xFF, 0xFF, 0xFF, // height = 0x7FFF_FFFF
        8, // bit_depth = 8
        6, // color_type = RGBA
        0, // compression
        0, // filter
        0, // interlace
    };

    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(std.testing.allocator);
    try png.appendSlice(std.testing.allocator, &png_signature);

    // IHDR
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 13 });
    try png.appendSlice(std.testing.allocator, "IHDR");
    try png.appendSlice(std.testing.allocator, &ihdr_data);
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    // IEND
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });
    try png.appendSlice(std.testing.allocator, "IEND");
    try png.appendSlice(std.testing.allocator, &[_]u8{ 0, 0, 0, 0 });

    try std.testing.expectError(error.ImageTooLarge, decodePng(std.testing.allocator, png.items));
}

const JpegTestEncoder = struct {
    const std_dc_lum_bits = [16]u8{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 };
    const std_dc_lum_vals = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };

    const std_ac_lum_bits = [16]u8{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 125 };
    const std_ac_lum_vals = [_]u8{
        0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12,
        0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
        0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08,
        0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
        0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16,
        0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
        0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39,
        0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
        0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
        0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
        0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79,
        0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
        0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98,
        0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
        0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6,
        0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
        0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4,
        0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
        0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea,
        0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
        0xf9, 0xfa,
    };

    const HuffLut = struct {
        codes: [256]u16 = @splat(0),
        lens: [256]u8 = @splat(0),

        fn init(counts: *const [16]u8, vals: []const u8) HuffLut {
            var lut = HuffLut{};
            var code: u32 = 0;
            var k: usize = 0;
            for (counts, 0..) |c, i| {
                const len: u8 = @intCast(i + 1);
                for (0..c) |_| {
                    const sym = vals[k];
                    lut.codes[sym] = @intCast(code);
                    lut.lens[sym] = len;
                    code += 1;
                    k += 1;
                }
                code <<= 1;
            }
            return lut;
        }
    };

    const BitWriter = struct {
        out: *std.ArrayList(u8),
        alloc: std.mem.Allocator,
        buf: u8 = 0,
        bits: u4 = 0,

        fn writeBits(self: *BitWriter, val: u16, count: u8) !void {
            var i: usize = count;
            while (i > 0) {
                i -= 1;
                const bit: u8 = @intCast((val >> @as(u4, @intCast(i))) & 1);
                self.buf = (self.buf << 1) | bit;
                self.bits += 1;
                if (self.bits == 8) {
                    try self.out.append(self.alloc, self.buf);
                    if (self.buf == 0xFF) {
                        try self.out.append(self.alloc, 0x00);
                    }
                    self.buf = 0;
                    self.bits = 0;
                }
            }
        }

        fn flush(self: *BitWriter) !void {
            if (self.bits > 0) {
                const pad: u8 = 8 - @as(u8, self.bits);
                try self.writeBits((@as(u16, 1) << @as(u4, @intCast(pad))) - 1, pad);
            }
        }
    };

    fn category(v: i32) u8 {
        var abs_v: u32 = @abs(v);
        var bits: u8 = 0;
        while (abs_v != 0) : (abs_v >>= 1) bits += 1;
        return bits;
    }

    fn writeSigned(bw: *BitWriter, v: i32, cat: u8) !void {
        if (cat == 0) return;
        const encoded: u16 = if (v >= 0)
            @intCast(v)
        else
            @intCast(v + (@as(i32, 1) << @as(u5, @intCast(cat))) - 1);
        try bw.writeBits(encoded, cat);
    }

    fn fdctBlock(samples: [64]u8, q_step: u16) [64]i32 {
        var dct_nat: [64]i32 = undefined;
        for (0..8) |v| {
            const cv: f64 = if (v == 0) 1.0 / @sqrt(2.0) else 1.0;
            for (0..8) |u| {
                const cu: f64 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
                var sum: f64 = 0.0;
                for (0..8) |y| {
                    const cos_y = @cos(@as(f64, @floatFromInt((2 * y + 1) * v)) * std.math.pi / 16.0);
                    for (0..8) |x| {
                        const cos_x = @cos(@as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0);
                        const p: f64 = @as(f64, @floatFromInt(samples[y * 8 + x])) - 128.0;
                        sum += p * cos_x * cos_y;
                    }
                }
                const coeff = 0.25 * cu * cv * sum;
                dct_nat[v * 8 + u] = @intFromFloat(@round(coeff / @as(f64, @floatFromInt(q_step))));
            }
        }
        var dct_zz: [64]i32 = undefined;
        for (0..64) |zi| {
            dct_zz[zi] = dct_nat[zigzag_to_natural[zi]];
        }
        return dct_zz;
    }

    fn encodeBlock(
        bw: *BitWriter,
        dc_lut: *const HuffLut,
        ac_lut: *const HuffLut,
        dc_pred: *i32,
        samples: [64]u8,
        q_step: u16,
    ) !void {
        const zz = fdctBlock(samples, q_step);
        const diff = zz[0] - dc_pred.*;
        dc_pred.* = zz[0];
        const dc_cat = category(diff);
        try bw.writeBits(dc_lut.codes[dc_cat], dc_lut.lens[dc_cat]);
        try writeSigned(bw, diff, dc_cat);

        var last_nz: usize = 0;
        for (1..64) |k| {
            if (zz[k] != 0) last_nz = k;
        }
        var k: usize = 1;
        while (k <= last_nz) {
            var run: usize = 0;
            while (k <= last_nz and zz[k] == 0) : (k += 1) {
                run += 1;
            }
            while (run >= 16) {
                try bw.writeBits(ac_lut.codes[0xF0], ac_lut.lens[0xF0]);
                run -= 16;
            }
            const val = zz[k];
            const cat = category(val);
            const rs: u8 = @intCast((run << 4) | cat);
            try bw.writeBits(ac_lut.codes[rs], ac_lut.lens[rs]);
            try writeSigned(bw, val, cat);
            k += 1;
        }
        if (last_nz < 63) {
            try bw.writeBits(ac_lut.codes[0x00], ac_lut.lens[0x00]);
        }
    }

    const EncodeOptions = struct {
        width: u16,
        height: u16,
        num_components: u8, // 1 or 3
        h_samp: [3]u8 = .{ 1, 1, 1 },
        v_samp: [3]u8 = .{ 1, 1, 1 },
        q_step: u16 = 1,
        use_16bit_dqt: bool = false,
        restart_interval: u16 = 0,
        include_app_and_com: bool = false,
    };

    fn appendU16BE(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u16) !void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .big);
        try out.appendSlice(alloc, &b);
    }

    fn encode(alloc: std.mem.Allocator, opts: EncodeOptions, planes: [3][]const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);

        // SOI
        try out.appendSlice(alloc, &.{ 0xFF, 0xD8 });

        if (opts.include_app_and_com) {
            // APP0 + COM
            try out.appendSlice(alloc, &.{ 0xFF, 0xE0, 0x00, 0x07, 'J', 'F', 'I', 'F', 0x00 });
            try out.appendSlice(alloc, &.{ 0xFF, 0xFE, 0x00, 0x06, 't', 'e', 's', 't' });
        }

        // DQT (table 0)
        try out.appendSlice(alloc, &.{ 0xFF, 0xDB });
        if (opts.use_16bit_dqt) {
            try appendU16BE(&out, alloc, 2 + 1 + 128);
            try out.append(alloc, 0x10); // pq=1, tq=0
            for (0..64) |_| try appendU16BE(&out, alloc, opts.q_step);
        } else {
            try appendU16BE(&out, alloc, 2 + 1 + 64);
            try out.append(alloc, 0x00); // pq=0, tq=0
            for (0..64) |_| try out.append(alloc, @intCast(opts.q_step));
        }

        // DHT (DC 0 and AC 0)
        try out.appendSlice(alloc, &.{ 0xFF, 0xC4 });
        const dc_len: u16 = 1 + 16 + std_dc_lum_vals.len;
        const ac_len: u16 = 1 + 16 + std_ac_lum_vals.len;
        try appendU16BE(&out, alloc, 2 + dc_len + ac_len);
        try out.append(alloc, 0x00);
        try out.appendSlice(alloc, &std_dc_lum_bits);
        try out.appendSlice(alloc, &std_dc_lum_vals);
        try out.append(alloc, 0x10);
        try out.appendSlice(alloc, &std_ac_lum_bits);
        try out.appendSlice(alloc, &std_ac_lum_vals);

        if (opts.restart_interval > 0) {
            try out.appendSlice(alloc, &.{ 0xFF, 0xDD, 0x00, 0x04 });
            try appendU16BE(&out, alloc, opts.restart_interval);
        }

        // SOF0
        try out.appendSlice(alloc, &.{ 0xFF, 0xC0 });
        try appendU16BE(&out, alloc, 8 + 3 * @as(u16, opts.num_components));
        try out.append(alloc, 8);
        try appendU16BE(&out, alloc, opts.height);
        try appendU16BE(&out, alloc, opts.width);
        try out.append(alloc, opts.num_components);
        for (0..opts.num_components) |ci| {
            try out.append(alloc, @intCast(ci + 1));
            try out.append(alloc, (opts.h_samp[ci] << 4) | opts.v_samp[ci]);
            try out.append(alloc, 0);
        }

        // SOS
        try out.appendSlice(alloc, &.{ 0xFF, 0xDA });
        try appendU16BE(&out, alloc, 6 + 2 * @as(u16, opts.num_components));
        try out.append(alloc, opts.num_components);
        for (0..opts.num_components) |ci| {
            try out.append(alloc, @intCast(ci + 1));
            try out.append(alloc, 0x00);
        }
        try out.appendSlice(alloc, &.{ 0x00, 0x3F, 0x00 });

        const dc_lut = HuffLut.init(&std_dc_lum_bits, &std_dc_lum_vals);
        const ac_lut = HuffLut.init(&std_ac_lum_bits, &std_ac_lum_vals);

        var max_h: usize = 1;
        var max_v: usize = 1;
        for (0..opts.num_components) |ci| {
            max_h = @max(max_h, opts.h_samp[ci]);
            max_v = @max(max_v, opts.v_samp[ci]);
        }
        const mcu_w = max_h * 8;
        const mcu_h = max_v * 8;
        const mcus_x = (@as(usize, opts.width) + mcu_w - 1) / mcu_w;
        const mcus_y = (@as(usize, opts.height) + mcu_h - 1) / mcu_h;
        const total_mcus = mcus_x * mcus_y;

        var bw = BitWriter{ .out = &out, .alloc = alloc };
        var dc_pred: [3]i32 = @splat(0);
        var mcu_idx: usize = 0;
        var rst_idx: usize = 0;

        for (0..mcus_y) |my| {
            for (0..mcus_x) |mx| {
                for (0..opts.num_components) |ci| {
                    const hs: usize = opts.h_samp[ci];
                    const vs: usize = opts.v_samp[ci];
                    const sx = max_h / hs;
                    const sy = max_v / vs;
                    const cw = (@as(usize, opts.width) + sx - 1) / sx;
                    const ch = (@as(usize, opts.height) + sy - 1) / sy;

                    for (0..vs) |by| {
                        for (0..hs) |bx| {
                            var blk: [64]u8 = undefined;
                            for (0..8) |ly| {
                                const gy = @min((my * vs + by) * 8 + ly, ch - 1);
                                for (0..8) |lx| {
                                    const gx = @min((mx * hs + bx) * 8 + lx, cw - 1);
                                    blk[ly * 8 + lx] = planes[ci][gy * cw + gx];
                                }
                            }
                            try encodeBlock(&bw, &dc_lut, &ac_lut, &dc_pred[ci], blk, opts.q_step);
                        }
                    }
                }

                mcu_idx += 1;
                if (opts.restart_interval > 0 and mcu_idx < total_mcus and (mcu_idx % opts.restart_interval) == 0) {
                    try bw.flush();
                    try out.appendSlice(alloc, &.{ 0xFF, @intCast(0xD0 + (rst_idx & 7)) });
                    rst_idx += 1;
                    dc_pred = @splat(0);
                }
            }
        }
        try bw.flush();

        // EOI
        try out.appendSlice(alloc, &.{ 0xFF, 0xD9 });
        return try out.toOwnedSlice(alloc);
    }
};

test "decodeJpeg decodes Grayscale baseline JPEG including non-8x8 dimensions" {
    const w: usize = 10;
    const h: usize = 6;
    var y_plane: [w * h]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            y_plane[y * w + x] = @intCast((x * 23 + y * 31) & 0xFF);
        }
    }

    const jpeg = try JpegTestEncoder.encode(std.testing.allocator, .{
        .width = w,
        .height = h,
        .num_components = 1,
    }, .{ &y_plane, &.{}, &.{} });
    defer std.testing.allocator.free(jpeg);

    const decoded = try decodeJpeg(std.testing.allocator, jpeg);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, w), decoded.width);
    try std.testing.expectEqual(@as(u32, h), decoded.height);
    for (0..w * h) |i| {
        const expected = y_plane[i];
        const r = decoded.pixels[i * 4 + 0];
        const g = decoded.pixels[i * 4 + 1];
        const b = decoded.pixels[i * 4 + 2];
        const a = decoded.pixels[i * 4 + 3];
        try std.testing.expectEqual(r, g);
        try std.testing.expectEqual(r, b);
        try std.testing.expectEqual(@as(u8, 255), a);
        try std.testing.expect(@abs(@as(i32, r) - @as(i32, expected)) <= 2);
    }
}

test "decodeJpeg decodes YCbCr 4:4:4 baseline JPEG with BT.601 color conversion" {
    const w: usize = 4;
    const h: usize = 2;
    // Red, Green, Blue, White on row 0; Black, Gray, Yellow, Cyan on row 1.
    const rgb_expected = [_][3]u8{
        .{ 255, 0, 0 }, .{ 0, 255, 0 },     .{ 0, 0, 255 },   .{ 255, 255, 255 },
        .{ 0, 0, 0 },   .{ 128, 128, 128 }, .{ 255, 255, 0 }, .{ 0, 255, 255 },
    };
    var y_plane: [w * h]u8 = undefined;
    var cb_plane: [w * h]u8 = undefined;
    var cr_plane: [w * h]u8 = undefined;
    for (rgb_expected, 0..) |rgb, i| {
        const r: f64 = @floatFromInt(rgb[0]);
        const g: f64 = @floatFromInt(rgb[1]);
        const b: f64 = @floatFromInt(rgb[2]);
        y_plane[i] = @intFromFloat(@round(std.math.clamp(0.299 * r + 0.587 * g + 0.114 * b, 0.0, 255.0)));
        cb_plane[i] = @intFromFloat(@round(std.math.clamp(128.0 - 0.168736 * r - 0.331264 * g + 0.5 * b, 0.0, 255.0)));
        cr_plane[i] = @intFromFloat(@round(std.math.clamp(128.0 + 0.5 * r - 0.418688 * g - 0.081312 * b, 0.0, 255.0)));
    }

    const jpeg = try JpegTestEncoder.encode(std.testing.allocator, .{
        .width = w,
        .height = h,
        .num_components = 3,
        .h_samp = .{ 1, 1, 1 },
        .v_samp = .{ 1, 1, 1 },
    }, .{ &y_plane, &cb_plane, &cr_plane });
    defer std.testing.allocator.free(jpeg);

    const decoded = try decodeJpeg(std.testing.allocator, jpeg);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, w), decoded.width);
    try std.testing.expectEqual(@as(u32, h), decoded.height);
    for (rgb_expected, 0..) |exp, i| {
        const dr = @abs(@as(i32, decoded.pixels[i * 4 + 0]) - @as(i32, exp[0]));
        const dg = @abs(@as(i32, decoded.pixels[i * 4 + 1]) - @as(i32, exp[1]));
        const db = @abs(@as(i32, decoded.pixels[i * 4 + 2]) - @as(i32, exp[2]));
        try std.testing.expect(dr <= 4 and dg <= 4 and db <= 4);
        try std.testing.expectEqual(@as(u8, 255), decoded.pixels[i * 4 + 3]);
    }
}

test "decodeJpeg decodes YCbCr 4:2:0, 4:2:2, and 4:4:0 baseline JPEGs" {
    // 4:2:0 with 10x10 dimensions (spans 1 MCU of 16x16 with edge clipping)
    {
        const w: usize = 10;
        const h: usize = 10;
        const cw: usize = 5;
        const ch: usize = 5;
        var y_plane: [w * h]u8 = undefined;
        var cb_plane: [cw * ch]u8 = undefined;
        var cr_plane: [cw * ch]u8 = undefined;
        for (0..h) |y| {
            for (0..w) |x| {
                y_plane[y * w + x] = if (x < 4) 76 else 226;
            }
        }
        for (0..ch) |y| {
            for (0..cw) |x| {
                if (x < 2) {
                    cb_plane[y * cw + x] = 85;
                    cr_plane[y * cw + x] = 255; // Reddish left
                } else {
                    cb_plane[y * cw + x] = 1;
                    cr_plane[y * cw + x] = 148; // Yellowish right
                }
            }
        }
        const jpeg = try JpegTestEncoder.encode(std.testing.allocator, .{
            .width = w,
            .height = h,
            .num_components = 3,
            .h_samp = .{ 2, 1, 1 },
            .v_samp = .{ 2, 1, 1 },
        }, .{ &y_plane, &cb_plane, &cr_plane });
        defer std.testing.allocator.free(jpeg);

        const decoded = try decodeJpeg(std.testing.allocator, jpeg);
        defer decoded.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u32, w), decoded.width);
        try std.testing.expectEqual(@as(u32, h), decoded.height);
        // Top-left (0, 0) should be red-dominant; bottom-right (9, 9) should be bright yellow-ish.
        try std.testing.expect(decoded.pixels[0] > 220 and decoded.pixels[1] < 20 and decoded.pixels[2] < 20);
        const br = ((9 * w) + 9) * 4;
        try std.testing.expect(decoded.pixels[br + 0] > 220 and decoded.pixels[br + 1] > 220 and decoded.pixels[br + 2] < 30);
    }

    // 4:2:2 (H=2,V=1) and 4:4:0 (H=1,V=2)
    inline for (.{ .{ 2, 1 }, .{ 1, 2 } }) |hv| {
        const w: usize = 8;
        const h: usize = 8;
        const cw = w / hv[0];
        const ch = h / hv[1];
        var y_plane: [w * h]u8 = @splat(150);
        var cb_plane: [cw * ch]u8 = @splat(255); // High Cb -> Blue-ish
        var cr_plane: [cw * ch]u8 = @splat(107);
        _ = &y_plane;
        _ = &cb_plane;
        _ = &cr_plane;

        const jpeg = try JpegTestEncoder.encode(std.testing.allocator, .{
            .width = w,
            .height = h,
            .num_components = 3,
            .h_samp = .{ hv[0], 1, 1 },
            .v_samp = .{ hv[1], 1, 1 },
        }, .{ &y_plane, &cb_plane, &cr_plane });
        defer std.testing.allocator.free(jpeg);

        const decoded = try decodeJpeg(std.testing.allocator, jpeg);
        defer decoded.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u32, w), decoded.width);
        try std.testing.expectEqual(@as(u32, h), decoded.height);
        try std.testing.expect(decoded.pixels[2] > 240);
        try std.testing.expectEqual(@as(u8, 255), decoded.pixels[3]);
    }
}

test "decodeJpeg handles 16-bit DQT, APPn/COM skip, byte stuffing, and DRI restart intervals" {
    // 24x8 image -> 3 MCUs horizontally; DRI=1 emits RST0 and RST1 between MCUs.
    // High-contrast pixel jumps induce 0xFF 0x00 byte stuffing in the entropy stream.
    const w: usize = 24;
    const h: usize = 8;
    var y_plane: [w * h]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            y_plane[y * w + x] = if (((x + y) & 1) == 0) 255 else 0;
        }
    }

    const jpeg = try JpegTestEncoder.encode(std.testing.allocator, .{
        .width = w,
        .height = h,
        .num_components = 1,
        .q_step = 2,
        .use_16bit_dqt = true,
        .restart_interval = 1,
        .include_app_and_com = true,
    }, .{ &y_plane, &.{}, &.{} });
    defer std.testing.allocator.free(jpeg);

    // Confirm our test stream actually exercises 0xFF 0x00 byte stuffing and RST0/RST1.
    try std.testing.expect(std.mem.indexOf(u8, jpeg, &.{ 0xFF, 0xD0 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, jpeg, &.{ 0xFF, 0xD1 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, jpeg, &.{ 0xFF, 0x00 }) != null);

    const decoded = try decodeJpeg(std.testing.allocator, jpeg);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, w), decoded.width);
    try std.testing.expectEqual(@as(u32, h), decoded.height);
    for (0..w * h) |i| {
        const expected = y_plane[i];
        try std.testing.expect(@abs(@as(i32, decoded.pixels[i * 4]) - @as(i32, expected)) <= 4);
        try std.testing.expectEqual(@as(u8, 255), decoded.pixels[i * 4 + 3]);
    }
}

test "decodeJpeg rejects progressive SOF2, invalid markers, truncated streams, and oversized dimensions" {
    // 1. Progressive SOF2
    const sof2 = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xC2,
        0x00, 0x0B,
        8,    0x00,
        0x08, 0x00,
        0x08, 1,
        1,    0x11,
        0,    0xFF,
        0xD9,
    };
    try std.testing.expectError(error.UnsupportedProgressiveJpeg, decodeJpeg(std.testing.allocator, &sof2));

    // 2. Invalid marker
    const bad_marker = [_]u8{ 0xFF, 0xD8, 0xFF, 0x55, 0x00, 0x02, 0xFF, 0xD9 };
    try std.testing.expectError(error.InvalidJpegMarker, decodeJpeg(std.testing.allocator, &bad_marker));

    // 3. Invalid signature / truncated
    try std.testing.expectError(error.InvalidJpegSignature, decodeJpeg(std.testing.allocator, &.{ 0x00, 0x01 }));
    try std.testing.expectError(error.TruncatedJpeg, decodeJpeg(std.testing.allocator, &.{ 0xFF, 0xD8 }));

    // 4. Zero dimensions
    const zero_dim = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xC0,
        0x00, 0x0B,
        8,    0x00,
        0x00, 0x00,
        0x08, 1,
        1,    0x11,
        0,    0xFF,
        0xD9,
    };
    try std.testing.expectError(error.InvalidJpegDimensions, decodeJpeg(std.testing.allocator, &zero_dim));

    // 5. Dimensions exceeding MAX_IMAGE_DIM (16385 x 8)
    const too_wide = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xC0,
        0x00, 0x0B,
        8,    0x00,
        0x08, 0x40,
        0x01, 1,
        1,    0x11,
        0,    0xFF,
        0xD9,
    };
    try std.testing.expectError(error.ImageTooLarge, decodeJpeg(std.testing.allocator, &too_wide));

    // 6. Dimensions within MAX_IMAGE_DIM (16384 x 16384) but exceeding MAX_DECODED_BYTES (256 MiB)
    const too_many_bytes = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xC0,
        0x00, 0x0B,
        8,    0x40,
        0x00, 0x40,
        0x00, 1,
        1,    0x11,
        0,    0xFF,
        0xD9,
    };
    try std.testing.expectError(error.ImageTooLarge, decodeJpeg(std.testing.allocator, &too_many_bytes));

    // 7. Corrupted entropy stream after allocation must clean up with zero leaks
    const y_plane: [64]u8 = @splat(128);
    const valid = try JpegTestEncoder.encode(std.testing.allocator, .{
        .width = 8,
        .height = 8,
        .num_components = 1,
    }, .{ &y_plane, &.{}, &.{} });
    defer std.testing.allocator.free(valid);

    // Truncate right before EOI (missing EOI) -> error.TruncatedJpeg, rgba freed cleanly.
    try std.testing.expectError(error.TruncatedJpeg, decodeJpeg(std.testing.allocator, valid[0 .. valid.len - 2]));

    // Corrupt entropy stream with an unescaped marker -> error.InvalidJpegEntropyData, rgba freed cleanly.
    const sos_pos = std.mem.indexOf(u8, valid, &.{ 0xFF, 0xDA }).?;
    const sos_len = std.mem.readInt(u16, valid[sos_pos + 2 ..][0..2], .big);
    const entropy_start = sos_pos + 2 + sos_len;
    const corrupted = try std.testing.allocator.dupe(u8, valid);
    defer std.testing.allocator.free(corrupted);
    corrupted[entropy_start] = 0xFF;
    if (entropy_start + 1 < corrupted.len) corrupted[entropy_start + 1] = 0x12;
    try std.testing.expectError(error.InvalidJpegEntropyData, decodeJpeg(std.testing.allocator, corrupted));
}

test "decodeImage dispatches PNG and JPEG and rejects unknown formats" {
    try std.testing.expectError(error.UnsupportedImageFormat, decodeImage(std.testing.allocator, "GIF89a"));
    try std.testing.expectError(error.UnsupportedImageFormat, decodeImage(std.testing.allocator, &.{}));

    const y_plane: [16]u8 = @splat(200);
    const jpeg = try JpegTestEncoder.encode(std.testing.allocator, .{
        .width = 4,
        .height = 4,
        .num_components = 1,
    }, .{ &y_plane, &.{}, &.{} });
    defer std.testing.allocator.free(jpeg);

    const decoded_jpg = try decodeImage(std.testing.allocator, jpeg);
    defer decoded_jpg.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 4), decoded_jpg.width);
    try std.testing.expectEqual(@as(u32, 4), decoded_jpg.height);
    try std.testing.expect(@abs(@as(i32, decoded_jpg.pixels[0]) - 200) <= 1);

    // Build a minimal 1x1 RGBA PNG and verify full decodeImage PNG dispatch.
    const raw_scanline = [_]u8{ 0, 12, 34, 56, 255 };
    const adler = std.hash.Adler32.hash(&raw_scanline);
    const zlib_payload = [_]u8{
        0x78, 0x01, 0x01, 0x05, 0x00, 0xfa, 0xff,
    } ++ raw_scanline ++ [_]u8{
        @intCast((adler >> 24) & 0xff),
        @intCast((adler >> 16) & 0xff),
        @intCast((adler >> 8) & 0xff),
        @intCast(adler & 0xff),
    };
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(std.testing.allocator);
    try png.appendSlice(std.testing.allocator, &png_signature);
    try png.appendSlice(std.testing.allocator, &.{ 0, 0, 0, 13 });
    try png.appendSlice(std.testing.allocator, "IHDR");
    try png.appendSlice(std.testing.allocator, &.{ 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0 });
    try png.appendSlice(std.testing.allocator, &.{ 0, 0, 0, 0 });
    var idat_len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &idat_len_be, @intCast(zlib_payload.len), .big);
    try png.appendSlice(std.testing.allocator, &idat_len_be);
    try png.appendSlice(std.testing.allocator, "IDAT");
    try png.appendSlice(std.testing.allocator, &zlib_payload);
    try png.appendSlice(std.testing.allocator, &.{ 0, 0, 0, 0 });
    try png.appendSlice(std.testing.allocator, &.{ 0, 0, 0, 0 });
    try png.appendSlice(std.testing.allocator, "IEND");
    try png.appendSlice(std.testing.allocator, &.{ 0, 0, 0, 0 });

    const decoded_png = try decodeImage(std.testing.allocator, png.items);
    defer decoded_png.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), decoded_png.width);
    try std.testing.expectEqual(@as(u32, 1), decoded_png.height);
    try std.testing.expectEqualSlices(u8, &.{ 12, 34, 56, 255 }, decoded_png.pixels);
}

/// Test helper: builds an 8-bit, single-IDAT (stored zlib block) PNG with an optional `tRNS` chunk.
/// CRC fields are zero because `decodePng` does not validate them.
fn buildTestPng(
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    color_type: u8,
    raw_scanlines: []const u8,
    trns: ?[]const u8,
) !std.ArrayList(u8) {
    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(allocator);
    try png.appendSlice(allocator, &png_signature);

    var be: [4]u8 = undefined;
    try png.appendSlice(allocator, &.{ 0, 0, 0, 13 });
    try png.appendSlice(allocator, "IHDR");
    std.mem.writeInt(u32, &be, width, .big);
    try png.appendSlice(allocator, &be);
    std.mem.writeInt(u32, &be, height, .big);
    try png.appendSlice(allocator, &be);
    try png.appendSlice(allocator, &.{ 8, color_type, 0, 0, 0 });
    try png.appendSlice(allocator, &.{ 0, 0, 0, 0 });

    if (trns) |t| {
        std.mem.writeInt(u32, &be, @intCast(t.len), .big);
        try png.appendSlice(allocator, &be);
        try png.appendSlice(allocator, "tRNS");
        try png.appendSlice(allocator, t);
        try png.appendSlice(allocator, &.{ 0, 0, 0, 0 });
    }

    const len: u16 = @intCast(raw_scanlines.len);
    const adler = std.hash.Adler32.hash(raw_scanlines);
    std.mem.writeInt(u32, &be, @intCast(2 + 5 + raw_scanlines.len + 4), .big);
    try png.appendSlice(allocator, &be);
    try png.appendSlice(allocator, "IDAT");
    try png.appendSlice(allocator, &.{ 0x78, 0x01, 0x01, @truncate(len), @truncate(len >> 8), @truncate(~len), @truncate(~len >> 8) });
    try png.appendSlice(allocator, raw_scanlines);
    std.mem.writeInt(u32, &be, adler, .big);
    try png.appendSlice(allocator, &be);
    try png.appendSlice(allocator, &.{ 0, 0, 0, 0 });

    try png.appendSlice(allocator, &.{ 0, 0, 0, 0 });
    try png.appendSlice(allocator, "IEND");
    try png.appendSlice(allocator, &.{ 0, 0, 0, 0 });
    return png;
}

test "decodePng applies grayscale tRNS color key" {
    const gpa = std.testing.allocator;
    // 3x1 grayscale: 10, 20, 30; tRNS keys gray sample 20 (16-bit big-endian).
    var png = try buildTestPng(gpa, 3, 1, 0, &.{ 0, 10, 20, 30 }, &.{ 0, 20 });
    defer png.deinit(gpa);
    const decoded = try decodePng(gpa, png.items);
    defer decoded.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{
        10, 10, 10, 255,
        20, 20, 20, 0,
        30, 30, 30, 255,
    }, decoded.pixels);
}

test "decodePng applies truecolor tRNS color key" {
    const gpa = std.testing.allocator;
    // 3x1 RGB; tRNS keys (4, 5, 6) as three 16-bit big-endian samples. (4, 5, 7) differs in blue only.
    var png = try buildTestPng(gpa, 3, 1, 2, &.{ 0, 1, 2, 3, 4, 5, 6, 4, 5, 7 }, &.{ 0, 4, 0, 5, 0, 6 });
    defer png.deinit(gpa);
    const decoded = try decodePng(gpa, png.items);
    defer decoded.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{
        1, 2, 3, 255,
        4, 5, 6, 0,
        4, 5, 7, 255,
    }, decoded.pixels);
}

test "decodePng ignores out-of-range and malformed tRNS for grayscale and truecolor" {
    const gpa = std.testing.allocator;
    // A key above 255 cannot match an 8-bit sample (0x0114 must not be truncated to 20).
    var gray = try buildTestPng(gpa, 2, 1, 0, &.{ 0, 20, 21 }, &.{ 0x01, 20 });
    defer gray.deinit(gpa);
    const gray_decoded = try decodePng(gpa, gray.items);
    defer gray_decoded.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 20, 20, 20, 255, 21, 21, 21, 255 }, gray_decoded.pixels);

    // A truecolor tRNS with the wrong length is ignored rather than misread.
    var rgb = try buildTestPng(gpa, 1, 1, 2, &.{ 0, 4, 5, 6 }, &.{ 0, 4, 0, 5 });
    defer rgb.deinit(gpa);
    const rgb_decoded = try decodePng(gpa, rgb.items);
    defer rgb_decoded.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6, 255 }, rgb_decoded.pixels);
}

test "unfilterPaethRow matches the scalar Paeth predictor" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    inline for (1..5) |n| {
        for (0..64) |_| {
            var prev: [n * 97]u8 = undefined;
            var filt: [n * 97]u8 = undefined;
            random.bytes(&prev);
            random.bytes(&filt);
            var expected: [n * 97]u8 = undefined;
            for (0..prev.len) |i| {
                const left: u8 = if (i >= n) expected[i - n] else 0;
                const upper_left: u8 = if (i >= n) prev[i - n] else 0;
                expected[i] = filt[i] +% paethPredictor(left, prev[i], upper_left);
            }
            var actual: [n * 97]u8 = undefined;
            unfilterPaethRow(n, &actual, &filt, &prev);
            try std.testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
}
