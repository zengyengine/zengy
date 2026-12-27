//! GPU-ready texture data: a format, a size and a mip chain, block compressed or not.
//!
//! - `parse` reads the 2D textures of KTX2 files (stored plain, or with Zstandard or zlib) and DDS files.
//! - `compress` builds a BC texture with its mip chain from RGBA8 pixels.
//! - `encodeKtx2` writes a BC texture as a KTX2 file.
//!
//! Upload a `TextureData` with `TextureStore.create` or `graphics.createTextureFromImage`.

const std = @import("std");
const gpu = @import("gpu.zig");
const block_codec = @import("block_codec.zig");

/// Largest accepted width or height.
pub const MAX_DIMENSION: u32 = 16_384;
/// Longest mip chain of a texture of `MAX_DIMENSION`.
pub const MAX_LEVELS: u32 = 15;
/// Largest accepted size of all levels together (1 GiB).
pub const MAX_BYTES: u64 = 1 << 30;

/// A 2D texture in the memory layout the GPU takes.
pub const TextureData = struct {
    format: gpu.TextureFormat,
    width: u32,
    height: u32,
    level_count: u32,
    /// Start of each level in `bytes`, largest level first. Entries past `level_count` are unused.
    offsets: [MAX_LEVELS]usize = @splat(0),
    /// Tightly packed rows of texels or blocks. Owned.
    bytes: []u8,

    /// Frees `bytes` with the allocator that made the texture.
    pub fn deinit(self: *TextureData, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.* = undefined;
    }

    /// Size in texels of level `index`.
    pub fn levelSize(self: *const TextureData, index: u32) [2]u32 {
        return .{ @max(self.width >> @intCast(index), 1), @max(self.height >> @intCast(index), 1) };
    }

    /// Bytes of level `index`. Borrowed from `bytes`.
    pub fn level(self: *const TextureData, index: u32) []const u8 {
        std.debug.assert(index < self.level_count);
        const size = self.levelSize(index);
        return self.bytes[self.offsets[index]..][0..@intCast(self.format.imageByteSize(size[0], size[1]))];
    }

    /// Reserves `bytes` for `level_count` packed levels. The bytes are undefined.
    fn alloc(allocator: std.mem.Allocator, format: gpu.TextureFormat, width: u32, height: u32, level_count: u32) !TextureData {
        if (width == 0 or height == 0 or width > MAX_DIMENSION or height > MAX_DIMENSION) return error.InvalidTextureSize;
        if (level_count == 0 or level_count > fullChain(width, height)) return error.InvalidTextureData;
        var self: TextureData = .{ .format = format, .width = width, .height = height, .level_count = level_count, .bytes = &.{} };
        var total: u64 = 0;
        for (0..level_count) |i| {
            const size = self.levelSize(@intCast(i));
            self.offsets[i] = @intCast(total);
            total += format.imageByteSize(size[0], size[1]);
            if (total > MAX_BYTES) return error.InvalidTextureSize;
        }
        self.bytes = try allocator.alloc(u8, @intCast(total));
        return self;
    }

    fn levelMut(self: *TextureData, index: u32) []u8 {
        return @constCast(self.level(index));
    }
};

/// Number of levels down to 1x1.
pub fn fullChain(width: u32, height: u32) u32 {
    return std.math.log2_int(u32, @max(width, height, 1)) + 1;
}

const ktx2_identifier = [12]u8{ 0xAB, 'K', 'T', 'X', ' ', '2', '0', 0xBB, '\r', '\n', 0x1A, '\n' };

/// True when `bytes` starts like a KTX2 or DDS file.
pub fn isContainer(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, &ktx2_identifier) or std.mem.startsWith(u8, bytes, "DDS ");
}

/// Reads a KTX2 or DDS file. The caller calls `TextureData.deinit`.
/// Errors: `UnsupportedImageFormat` for another signature, `UnsupportedTextureLayout` for arrays, cube maps and volumes,
/// `UnsupportedTextureFormat` for a format or supercompression the engine does not read (Basis Universal is one),
/// `InvalidTextureData`, `InvalidTextureSize`, `OutOfMemory`.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !TextureData {
    if (std.mem.startsWith(u8, bytes, &ktx2_identifier)) return parseKtx2(allocator, bytes);
    if (std.mem.startsWith(u8, bytes, "DDS ")) return parseDds(allocator, bytes);
    return error.UnsupportedImageFormat;
}

fn int(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

fn slice(bytes: []const u8, offset: u64, len: u64) error{InvalidTextureData}![]const u8 {
    if (offset > bytes.len or len > bytes.len - offset) return error.InvalidTextureData;
    return bytes[@intCast(offset)..][0..@intCast(len)];
}

// ---------------------------------------------------------------------------------------------
// KTX2
// ---------------------------------------------------------------------------------------------

/// `VkFormat` values of the formats a KTX2 file may use here. When two values share a format, the first one is written.
const vk_formats = [_]struct { u32, gpu.TextureFormat }{
    .{ 9, .r8_unorm },              .{ 16, .rg8_unorm },
    .{ 37, .rgba8_unorm },          .{ 43, .rgba8_unorm_srgb },
    .{ 44, .bgra8_unorm },          .{ 50, .bgra8_unorm_srgb },
    .{ 97, .rgba16_float },         .{ 133, .bc1_rgba_unorm },
    .{ 134, .bc1_rgba_unorm_srgb }, .{ 131, .bc1_rgba_unorm },
    .{ 132, .bc1_rgba_unorm_srgb }, .{ 137, .bc3_rgba_unorm },
    .{ 138, .bc3_rgba_unorm_srgb }, .{ 139, .bc4_r_unorm },
    .{ 141, .bc5_rg_unorm },        .{ 143, .bc6h_rgb_ufloat },
    .{ 145, .bc7_rgba_unorm },      .{ 146, .bc7_rgba_unorm_srgb },
    .{ 147, .etc2_rgb8_unorm },     .{ 148, .etc2_rgb8_unorm_srgb },
    .{ 151, .etc2_rgba8_unorm },    .{ 152, .etc2_rgba8_unorm_srgb },
    .{ 157, .astc_4x4_unorm },      .{ 158, .astc_4x4_unorm_srgb },
    .{ 165, .astc_6x6_unorm },      .{ 166, .astc_6x6_unorm_srgb },
    .{ 171, .astc_8x8_unorm },      .{ 172, .astc_8x8_unorm_srgb },
};

const ktx2_header_size = 80;

fn parseKtx2(allocator: std.mem.Allocator, bytes: []const u8) !TextureData {
    if (bytes.len < ktx2_header_size) return error.InvalidTextureData;
    const format = for (vk_formats) |entry| {
        if (entry[0] == int(u32, bytes, 12)) break entry[1];
    } else return error.UnsupportedTextureFormat;
    // pixelDepth and layerCount are 0 for a plain 2D texture, and faceCount is 1.
    if (int(u32, bytes, 28) != 0 or int(u32, bytes, 32) > 1 or int(u32, bytes, 36) != 1) return error.UnsupportedTextureLayout;
    const supercompression = int(u32, bytes, 44);
    if (supercompression != 0 and supercompression != 2 and supercompression != 3) return error.UnsupportedTextureFormat;
    // A level count of 0 asks the loader to build the mips from the one stored level.
    var out = try TextureData.alloc(allocator, format, int(u32, bytes, 20), int(u32, bytes, 24), @max(int(u32, bytes, 40), 1));
    errdefer out.deinit(allocator);
    const index = try slice(bytes, ktx2_header_size, @as(u64, out.level_count) * 24);
    for (0..out.level_count) |i| {
        const stored = try slice(bytes, int(u64, index, i * 24), int(u64, index, i * 24 + 8));
        const target = out.levelMut(@intCast(i));
        switch (supercompression) {
            2 => try inflateZstd(allocator, stored, target),
            3 => try inflateZlib(stored, target),
            else => {
                if (stored.len != target.len) return error.InvalidTextureData;
                @memcpy(target, stored);
            },
        }
    }
    return out;
}

fn inflateZstd(allocator: std.mem.Allocator, stored: []const u8, target: []u8) !void {
    const zstd = std.compress.zstd;
    const buffer = try allocator.alloc(u8, zstd.default_window_len + zstd.block_size_max);
    defer allocator.free(buffer);
    var input: std.Io.Reader = .fixed(stored);
    var stream: zstd.Decompress = .init(&input, buffer, .{});
    try readExactly(&stream.reader, target);
}

fn inflateZlib(stored: []const u8, target: []u8) !void {
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var input: std.Io.Reader = .fixed(stored);
    var stream: std.compress.flate.Decompress = .init(&input, .zlib, &window);
    try readExactly(&stream.reader, target);
}

fn readExactly(reader: *std.Io.Reader, target: []u8) error{InvalidTextureData}!void {
    var writer: std.Io.Writer = .fixed(target);
    reader.streamExact(&writer, target.len) catch return error.InvalidTextureData;
}

/// Writes `data` as a KTX2 file without supercompression. The caller frees the result with `allocator`.
/// Errors: `UnsupportedTextureFormat` when the format is not one `compress` writes, `OutOfMemory`.
pub fn encodeKtx2(allocator: std.mem.Allocator, data: *const TextureData) ![]u8 {
    if (!block_codec.canEncode(data.format)) return error.UnsupportedTextureFormat;
    const vk_format = for (vk_formats) |entry| {
        if (entry[1] == data.format) break entry[0];
    } else unreachable; // Every encodable format is in the table.
    const block: usize = data.format.bytesPerBlock();
    const srgb = data.format.isSrgb();

    // Khronos data format descriptor: the color model, and the bit range and channel of each sample in a block.
    const Sample = struct { offset: u16, bits: u8, channel: u8 };
    const model: u8, const samples: []const Sample = switch (data.format) {
        .bc1_rgba_unorm, .bc1_rgba_unorm_srgb => .{ 128, &.{.{ .offset = 0, .bits = 64, .channel = 0 }} },
        // Alpha is channel 15; bit 4 marks it linear in an sRGB texture.
        .bc3_rgba_unorm, .bc3_rgba_unorm_srgb => .{ 130, &.{ .{ .offset = 0, .bits = 64, .channel = if (srgb) 15 | 16 else 15 }, .{ .offset = 64, .bits = 64, .channel = 0 } } },
        .bc4_r_unorm => .{ 131, &.{.{ .offset = 0, .bits = 64, .channel = 0 }} },
        .bc5_rg_unorm => .{ 132, &.{ .{ .offset = 0, .bits = 64, .channel = 0 }, .{ .offset = 64, .bits = 64, .channel = 1 } } },
        else => .{ 134, &.{.{ .offset = 0, .bits = 128, .channel = 0 }} },
    };
    const descriptor_len = 4 + 24 + 16 * samples.len;
    const descriptor_at = ktx2_header_size + 24 * @as(usize, data.level_count);
    var total = std.mem.alignForward(usize, descriptor_at + descriptor_len, block);
    const levels_at = total;
    total += data.bytes.len;

    const out = try allocator.alloc(u8, total);
    @memset(out, 0);
    const put = struct {
        fn f(comptime T: type, to: []u8, at: usize, value: T) void {
            std.mem.writeInt(T, to[at..][0..@sizeOf(T)], value, .little);
        }
    }.f;
    out[0..12].* = ktx2_identifier;
    for ([_]u32{ vk_format, 1, data.width, data.height, 0, 0, 1, data.level_count, 0, @intCast(descriptor_at), @intCast(descriptor_len) }, 0..) |value, i| {
        put(u32, out, 12 + i * 4, value);
    }
    // The file stores the smallest level first, so that a stream shows a small image early.
    var at = levels_at;
    var i = data.level_count;
    while (i > 0) {
        i -= 1;
        const bytes = data.level(i);
        @memcpy(out[at..][0..bytes.len], bytes);
        const entry = ktx2_header_size + 24 * @as(usize, i);
        put(u64, out, entry, at);
        put(u64, out, entry + 8, bytes.len);
        put(u64, out, entry + 16, bytes.len);
        at += bytes.len;
    }
    const descriptor = out[descriptor_at..][0..descriptor_len];
    put(u32, descriptor, 0, @intCast(descriptor_len));
    put(u16, descriptor, 8, 2); // Version of the descriptor block.
    put(u16, descriptor, 10, @intCast(descriptor_len - 4));
    descriptor[12] = model;
    descriptor[13] = 1; // BT.709 primaries.
    descriptor[14] = if (srgb) 2 else 1;
    descriptor[16] = 3; // Block of 4x4 texels, stored minus one.
    descriptor[17] = 3;
    descriptor[20] = @intCast(block);
    for (samples, 0..) |sample, s| {
        const to = descriptor[28 + s * 16 ..][0..16];
        put(u16, to, 0, sample.offset);
        to[2] = sample.bits - 1;
        to[3] = sample.channel;
        put(u32, to, 12, std.math.maxInt(u32));
    }
    return out;
}

// ---------------------------------------------------------------------------------------------
// DDS
// ---------------------------------------------------------------------------------------------

/// `DXGI_FORMAT` values read from the DX10 header.
const dxgi_formats = [_]struct { u32, gpu.TextureFormat }{
    .{ 10, .rgba16_float },        .{ 28, .rgba8_unorm },
    .{ 29, .rgba8_unorm_srgb },    .{ 49, .rg8_unorm },
    .{ 61, .r8_unorm },            .{ 71, .bc1_rgba_unorm },
    .{ 72, .bc1_rgba_unorm_srgb }, .{ 77, .bc3_rgba_unorm },
    .{ 78, .bc3_rgba_unorm_srgb }, .{ 80, .bc4_r_unorm },
    .{ 83, .bc5_rg_unorm },        .{ 87, .bgra8_unorm },
    .{ 91, .bgra8_unorm_srgb },    .{ 95, .bc6h_rgb_ufloat },
    .{ 98, .bc7_rgba_unorm },      .{ 99, .bc7_rgba_unorm_srgb },
};

fn parseDds(allocator: std.mem.Allocator, bytes: []const u8) !TextureData {
    if (bytes.len < 128 or int(u32, bytes, 4) != 124) return error.InvalidTextureData;
    const cube_map = 0x200;
    const volume = 0x200000;
    if (int(u32, bytes, 112) & (cube_map | volume) != 0) return error.UnsupportedTextureLayout;
    const has_fourcc = int(u32, bytes, 80) & 0x4 != 0;
    var data_at: usize = 128;
    const format: gpu.TextureFormat = if (has_fourcc) fourcc: {
        const code = bytes[84..88];
        if (std.mem.eql(u8, code, "DX10")) {
            if (bytes.len < 148) return error.InvalidTextureData;
            data_at = 148;
            const texture_2d = 3;
            // Bit 2 of the misc flags marks a cube map.
            if (int(u32, bytes, 132) != texture_2d or int(u32, bytes, 136) & 0x4 != 0 or int(u32, bytes, 140) > 1) return error.UnsupportedTextureLayout;
            for (dxgi_formats) |entry| if (entry[0] == int(u32, bytes, 128)) break :fourcc entry[1];
            return error.UnsupportedTextureFormat;
        }
        const codes = [_]struct { *const [4]u8, gpu.TextureFormat }{
            .{ "DXT1", .bc1_rgba_unorm }, .{ "DXT5", .bc3_rgba_unorm }, .{ "ATI1", .bc4_r_unorm },
            .{ "BC4U", .bc4_r_unorm },    .{ "ATI2", .bc5_rg_unorm },   .{ "BC5U", .bc5_rg_unorm },
        };
        for (codes) |entry| if (std.mem.eql(u8, code, entry[0])) break :fourcc entry[1];
        return error.UnsupportedTextureFormat;
    } else masks: {
        // Bits per texel, then the red, green, blue and alpha masks.
        const layout = [5]u32{ int(u32, bytes, 88), int(u32, bytes, 92), int(u32, bytes, 96), int(u32, bytes, 100), int(u32, bytes, 104) };
        if (std.mem.eql(u32, &layout, &.{ 32, 0xff, 0xff00, 0xff0000, 0xff000000 })) break :masks .rgba8_unorm;
        if (std.mem.eql(u32, &layout, &.{ 32, 0xff0000, 0xff00, 0xff, 0xff000000 })) break :masks .bgra8_unorm;
        return error.UnsupportedTextureFormat;
    };
    var out = try TextureData.alloc(allocator, format, int(u32, bytes, 16), int(u32, bytes, 12), @max(int(u32, bytes, 28), 1));
    errdefer out.deinit(allocator);
    @memcpy(out.bytes, try slice(bytes, data_at, out.bytes.len));
    return out;
}

// ---------------------------------------------------------------------------------------------
// Compression
// ---------------------------------------------------------------------------------------------

/// What the texels mean. It selects the color space of the format and how the mips are averaged.
pub const Usage = enum {
    /// sRGB color with linear alpha, averaged in linear light.
    color,
    /// Independent linear channels, such as roughness and occlusion.
    data,
    /// Tangent-space normals in 0..255, normalized again in each mip.
    normal,
};

/// Block format of a compressed texture.
pub const Encoding = enum {
    /// Color without alpha, 4 bits per texel.
    bc1,
    /// Color and alpha, 8 bits per texel. BC7 looks better at the same size.
    bc3,
    /// Red only, 4 bits per texel.
    bc4,
    /// Red and green, 8 bits per texel. A shader that samples normals must rebuild blue.
    bc5,
    /// Color and alpha, 8 bits per texel.
    bc7,

    fn format(self: Encoding, srgb: bool) gpu.TextureFormat {
        return switch (self) {
            .bc1 => if (srgb) .bc1_rgba_unorm_srgb else .bc1_rgba_unorm,
            .bc3 => if (srgb) .bc3_rgba_unorm_srgb else .bc3_rgba_unorm,
            .bc4 => .bc4_r_unorm,
            .bc5 => .bc5_rg_unorm,
            .bc7 => if (srgb) .bc7_rgba_unorm_srgb else .bc7_rgba_unorm,
        };
    }
};

/// Options for `compress`.
pub const CompressOptions = struct {
    usage: Usage = .color,
    encoding: Encoding = .bc7,
    /// Builds every level down to 1x1. Without it the texture has one level.
    mipmaps: bool = true,
};

/// Compresses tightly packed RGBA8 pixels. A block format needs sides that are multiples of four, so another size is
/// resampled to the next multiple. The caller calls `TextureData.deinit`.
/// Errors: `InvalidTextureSize`, `InvalidTextureData`, `OutOfMemory`.
pub fn compress(allocator: std.mem.Allocator, width: u32, height: u32, pixels: []const u8, options: CompressOptions) !TextureData {
    if (width == 0 or height == 0 or width > MAX_DIMENSION or height > MAX_DIMENSION) return error.InvalidTextureSize;
    if (pixels.len != @as(usize, width) * height * 4) return error.InvalidTextureData;
    const w = std.mem.alignForward(u32, width, 4);
    const h = std.mem.alignForward(u32, height, 4);
    var out = try TextureData.alloc(allocator, options.encoding.format(options.usage == .color), w, h, if (options.mipmaps) fullChain(w, h) else 1);
    errdefer out.deinit(allocator);

    var owned: ?[]u8 = if (w != width or h != height) try resample(allocator, pixels, .{ width, height }, .{ w, h }, options.usage) else null;
    defer if (owned) |p| allocator.free(p);
    for (0..out.level_count) |i| {
        const size = out.levelSize(@intCast(i));
        if (i > 0) {
            const next = try resample(allocator, owned orelse pixels, out.levelSize(@intCast(i - 1)), size, options.usage);
            if (owned) |p| allocator.free(p);
            owned = next;
        }
        const blocks = try block_codec.encode(allocator, out.format, size[0], size[1], owned orelse pixels);
        defer allocator.free(blocks);
        @memcpy(out.levelMut(@intCast(i)), blocks);
    }
    return out;
}

const srgb_to_linear: [256]f32 = table: {
    @setEvalBranchQuota(100_000);
    var values: [256]f32 = undefined;
    for (&values, 0..) |*v, i| {
        const c = @as(f32, @floatFromInt(i)) / 255;
        v.* = if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
    }
    break :table values;
};

/// Averages the source texels that each target texel covers. Handles odd sizes and small enlargements.
fn resample(allocator: std.mem.Allocator, pixels: []const u8, from: [2]u32, to: [2]u32, usage: Usage) ![]u8 {
    const out = try allocator.alloc(u8, @as(usize, to[0]) * to[1] * 4);
    const scale = [2]f32{
        @as(f32, @floatFromInt(from[0])) / @as(f32, @floatFromInt(to[0])),
        @as(f32, @floatFromInt(from[1])) / @as(f32, @floatFromInt(to[1])),
    };
    for (0..to[1]) |y| {
        const rows = Span.of(y, scale[1], from[1]);
        for (0..to[0]) |x| {
            const columns = Span.of(x, scale[0], from[0]);
            var sum: @Vector(4, f32) = @splat(0);
            var total: f32 = 0;
            for (rows.first..rows.last) |sy| for (columns.first..columns.last) |sx| {
                const texel = pixels[(sy * from[0] + sx) * 4 ..][0..4];
                const weight = rows.cover(sy) * columns.cover(sx);
                sum += @as(@Vector(4, f32), @splat(weight)) * toLinear(texel.*, usage);
                total += weight;
            };
            out[(y * to[0] + x) * 4 ..][0..4].* = fromLinear(sum / @as(@Vector(4, f32), @splat(total)), usage);
        }
    }
    return out;
}

/// The source texels under one target texel, along one axis.
const Span = struct {
    start: f32,
    end: f32,
    first: usize,
    last: usize,

    fn of(index: usize, scale: f32, limit: u32) Span {
        const start = @as(f32, @floatFromInt(index)) * scale;
        const end = start + scale;
        const first: usize = @min(@as(usize, @intFromFloat(start)), limit - 1);
        return .{ .start = start, .end = end, .first = first, .last = std.math.clamp(@as(usize, @intFromFloat(@ceil(end - 1e-3))), first + 1, limit) };
    }

    fn cover(self: Span, texel: usize) f32 {
        const at: f32 = @floatFromInt(texel);
        return @max(@min(self.end, at + 1) - @max(self.start, at), 1e-3);
    }
};

fn toLinear(texel: [4]u8, usage: Usage) @Vector(4, f32) {
    if (usage == .color) {
        return .{ srgb_to_linear[texel[0]], srgb_to_linear[texel[1]], srgb_to_linear[texel[2]], @as(f32, @floatFromInt(texel[3])) / 255 };
    }
    const v: @Vector(4, f32) = @floatFromInt(@as(@Vector(4, u8), texel));
    return v / @as(@Vector(4, f32), @splat(255));
}

fn fromLinear(value: @Vector(4, f32), usage: Usage) [4]u8 {
    var c: [4]f32 = value;
    switch (usage) {
        .data => {},
        .color => for (c[0..3]) |*v| {
            v.* = if (v.* <= 0.0031308) v.* * 12.92 else 1.055 * std.math.pow(f32, v.*, 1.0 / 2.4) - 0.055;
        },
        .normal => {
            var n = [3]f32{ c[0] * 2 - 1, c[1] * 2 - 1, c[2] * 2 - 1 };
            const length = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
            // Opposite normals can cancel out; the surface normal is the neutral answer.
            n = if (length > 1e-4) .{ n[0] / length, n[1] / length, n[2] / length } else .{ 0, 0, 1 };
            for (c[0..3], n) |*v, axis| v.* = axis * 0.5 + 0.5;
        },
    }
    var out: [4]u8 = undefined;
    for (&out, c) |*o, v| o.* = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
    return out;
}

/// Decompresses every level into `rgba8_unorm` or `rgba8_unorm_srgb`, for a device without the block format.
/// The caller calls `TextureData.deinit`. Errors: those of `block_codec.decode`.
pub fn decompress(allocator: std.mem.Allocator, data: *const TextureData) !TextureData {
    var out = try TextureData.alloc(allocator, if (data.format.isSrgb()) .rgba8_unorm_srgb else .rgba8_unorm, data.width, data.height, data.level_count);
    errdefer out.deinit(allocator);
    for (0..data.level_count) |i| {
        const size = data.levelSize(@intCast(i));
        const pixels = try block_codec.decode(allocator, data.format, size[0], size[1], data.level(@intCast(i)));
        defer allocator.free(pixels);
        @memcpy(out.levelMut(@intCast(i)), pixels);
    }
    return out;
}

// ---------------------------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------------------------

test "a compressed texture has a full chain and survives a KTX2 round trip" {
    const a = std.testing.allocator;
    var pixels: [16 * 8 * 4]u8 = undefined;
    for (0..128) |i| pixels[i * 4 ..][0..4].* = .{ 200, 40, 90, 255 };
    inline for (comptime std.enums.values(Encoding)) |encoding| {
        var data = try compress(a, 16, 8, &pixels, .{ .encoding = encoding });
        defer data.deinit(a);
        try std.testing.expectEqual(@as(u32, 5), data.level_count);
        try std.testing.expectEqual([2]u32{ 1, 1 }, data.levelSize(4));

        const file = try encodeKtx2(a, &data);
        defer a.free(file);
        try std.testing.expect(isContainer(file));
        var back = try parse(a, file);
        defer back.deinit(a);
        try std.testing.expectEqual(data.format, back.format);
        try std.testing.expectEqual(data.level_count, back.level_count);
        try std.testing.expectEqualSlices(u8, data.bytes, back.bytes);

        // The levels are stored smallest first, aligned to the block size.
        for (0..data.level_count) |i| try std.testing.expect(int(u64, file, 80 + i * 24) % data.format.bytesPerBlock() == 0);
        try std.testing.expect(int(u64, file, 80) > int(u64, file, 80 + 24));
    }
}

test "color mips average in linear light and normal mips stay normalized" {
    const a = std.testing.allocator;
    const checker = [_]u8{ 0, 0, 0, 255, 255, 255, 255, 255 };
    const color = try resample(a, &checker, .{ 2, 1 }, .{ 1, 1 }, .color);
    defer a.free(color);
    try std.testing.expectEqual(@as(u8, 188), color[0]);
    const data = try resample(a, &checker, .{ 2, 1 }, .{ 1, 1 }, .data);
    defer a.free(data);
    try std.testing.expectEqual(@as(u8, 128), data[0]);
    const slopes = [_]u8{ 255, 128, 128, 255, 128, 128, 255, 255 };
    const normal = try resample(a, &slopes, .{ 2, 1 }, .{ 1, 1 }, .normal);
    defer a.free(normal);
    for ([_]u8{ 218, 128, 218 }, normal[0..3]) |want, got| try std.testing.expect(@abs(@as(i32, want) - got) <= 1);
}

test "an odd size is resampled to whole blocks" {
    const a = std.testing.allocator;
    const pixels: [7 * 5 * 4]u8 = @splat(77);
    var data = try compress(a, 7, 5, &pixels, .{ .usage = .data });
    defer data.deinit(a);
    try std.testing.expectEqual([2]u32{ 8, 8 }, data.levelSize(0));
    var back = try decompress(a, &data);
    defer back.deinit(a);
    for (back.bytes) |v| try std.testing.expect(@abs(@as(i32, v) - 77) <= 1);
}

/// KTX2 file with one 4x1 `rgba8_unorm` level that is stored as `stored`.
fn testKtx2(comptime stored: []const u8, supercompression: u32) [104 + stored.len]u8 {
    var file: [104 + stored.len]u8 = @splat(0);
    file[0..12].* = ktx2_identifier;
    for ([_]u32{ 37, 1, 4, 1, 0, 0, 1, 1, supercompression }, 0..) |v, i| std.mem.writeInt(u32, file[12 + i * 4 ..][0..4], v, .little);
    for ([_]u64{ 104, stored.len, 16 }, 0..) |v, i| std.mem.writeInt(u64, file[80 + i * 8 ..][0..8], v, .little);
    @memcpy(file[104..], stored);
    return file;
}

test "KTX2 levels are read plain, with Zstandard and with zlib" {
    const a = std.testing.allocator;
    const want = "abcdefghijklmnop";
    // Zstandard frame with one raw block, and zlib stream with one stored block, both around `want`.
    const zstd = [_]u8{ 0x28, 0xB5, 0x2F, 0xFD, 0x20, 16, 0x81, 0, 0 } ++ want.*;
    const zlib = [_]u8{ 0x78, 0x01, 0x01, 16, 0, 0xEF, 0xFF } ++ want.* ++ [_]u8{ 0x36, 0x40, 0x06, 0x89 };
    const files = .{ testKtx2(want, 0), testKtx2(&zstd, 2), testKtx2(&zlib, 3) };
    inline for (files) |file| {
        var data = try parse(a, &file);
        defer data.deinit(a);
        try std.testing.expectEqualStrings(want, data.level(0));
    }
    // Truncated payloads fail instead of leaving undefined texels.
    const short = testKtx2(zstd[0..20], 2);
    try std.testing.expectError(error.InvalidTextureData, parse(a, &short));
    const plain = testKtx2(want[0..15], 0);
    try std.testing.expectError(error.InvalidTextureData, parse(a, &plain));
    const basis = testKtx2(want, 1);
    try std.testing.expectError(error.UnsupportedTextureFormat, parse(a, &basis));
}

fn testDds(comptime extra: usize, fourcc: *const [4]u8, levels: u32) [128 + extra]u8 {
    var file: [128 + extra]u8 = @splat(0);
    file[0..4].* = "DDS ".*;
    for ([_][2]u32{ .{ 4, 124 }, .{ 12, 8 }, .{ 16, 8 }, .{ 28, levels }, .{ 76, 32 }, .{ 80, 4 } }) |f| std.mem.writeInt(u32, file[f[0]..][0..4], f[1], .little);
    file[84..88].* = fourcc.*;
    return file;
}

test "DDS files give their format and mips, and refuse cube maps" {
    const a = std.testing.allocator;
    // 8x8 BC1 is four blocks, then one block for each smaller level.
    var legacy = testDds(8 * 7, "DXT1", 4);
    legacy[128 + 32] = 9;
    var data = try parse(a, &legacy);
    defer data.deinit(a);
    try std.testing.expectEqual(gpu.TextureFormat.bc1_rgba_unorm, data.format);
    try std.testing.expectEqual(@as(usize, 32), data.level(0).len);
    try std.testing.expectEqual(@as(u8, 9), data.level(1)[0]);

    var modern = testDds(20 + 64, "DX10", 1);
    for ([_]u32{ 99, 3, 0, 1 }, 0..) |v, i| std.mem.writeInt(u32, modern[128 + i * 4 ..][0..4], v, .little);
    var srgb = try parse(a, &modern);
    defer srgb.deinit(a);
    try std.testing.expectEqual(gpu.TextureFormat.bc7_rgba_unorm_srgb, srgb.format);

    std.mem.writeInt(u32, legacy[112..116], 0x200, .little);
    try std.testing.expectError(error.UnsupportedTextureLayout, parse(a, &legacy));
    try std.testing.expectError(error.InvalidTextureData, parse(a, modern[0..200]));
    try std.testing.expectError(error.UnsupportedImageFormat, parse(a, "GIF89a"));
}
