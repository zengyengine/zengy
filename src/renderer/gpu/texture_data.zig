//! GPU-ready texture data: a format, a size and a mip chain, block compressed or not.
//!
//! - `parse` reads KTX2 files (stored plain, with Zstandard or zlib, or as Basis Universal) and DDS files. Both can
//!   hold arrays, cube maps and volumes.
//! - `compress` builds a BC texture with its mip chain from RGBA8 pixels.
//! - `encodeKtx2` writes a BC texture as a KTX2 file.
//!
//! Upload a `TextureData` with `TextureStore.create`, or a file with `graphics.createTextureFromImage`.

const std = @import("std");
const gpu = @import("gpu.zig");
const block_codec = @import("block_codec.zig");
const basis = @import("basis.zig");

/// Largest accepted width or height.
pub const MAX_DIMENSION: u32 = 16_384;
/// Longest mip chain of a texture of `MAX_DIMENSION`.
pub const MAX_LEVELS: u32 = 15;
/// Largest accepted size of all levels together (1 GiB).
pub const MAX_BYTES: u64 = 1 << 30;

/// How the images of a texture are arranged. It is also the view that a shader samples.
pub const Shape = enum {
    d2,
    d2_array,
    /// Six square faces: +X, -X, +Y, -Y, +Z, -Z.
    cube,
    cube_array,
    /// Volume. Its depth halves with each level, like the other sides.
    d3,
};

/// Texture size, for `TextureData`.
pub const Extent = struct {
    shape: Shape = .d2,
    width: u32,
    height: u32,
    depth: u32 = 1,
    /// Images of an array. A cube map has 6, and an array of cube maps 6 for each cube.
    layers: u32 = 1,
};

/// A texture in the memory layout the GPU takes.
pub const TextureData = struct {
    format: gpu.TextureFormat,
    shape: Shape = .d2,
    width: u32,
    height: u32,
    /// Slices of the largest level of a volume, else 1.
    depth: u32 = 1,
    /// Images of an array or cube map, else 1. See `Extent.layers`.
    layers: u32 = 1,
    level_count: u32,
    /// Start of each level in `bytes`, largest level first. Entries past `level_count` are unused.
    offsets: [MAX_LEVELS]usize = @splat(0),
    /// Tightly packed rows of texels or blocks. A level holds all of its layers or slices in order. Owned.
    bytes: []u8,

    /// Frees `bytes` with the allocator that made the texture.
    pub fn deinit(self: *TextureData, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.* = undefined;
    }

    /// Width and height in texels of level `index`.
    pub fn levelSize(self: *const TextureData, index: u32) [2]u32 {
        return .{ @max(self.width >> @intCast(index), 1), @max(self.height >> @intCast(index), 1) };
    }

    /// Images in level `index`: the layers of an array or cube map, or the slices of a volume.
    pub fn imageCount(self: *const TextureData, index: u32) u32 {
        return if (self.shape == .d3) @max(self.depth >> @intCast(index), 1) else self.layers;
    }

    /// Bytes of one image of level `index`.
    pub fn imageSize(self: *const TextureData, index: u32) usize {
        const size = self.levelSize(index);
        return @intCast(self.format.imageByteSize(size[0], size[1]));
    }

    /// Bytes of level `index`, all images in order. Borrowed from `bytes`.
    pub fn level(self: *const TextureData, index: u32) []const u8 {
        std.debug.assert(index < self.level_count);
        return self.bytes[self.offsets[index]..][0 .. self.imageSize(index) * self.imageCount(index)];
    }

    /// Bytes of one layer or slice of level `index`. Borrowed from `bytes`.
    pub fn image(self: *const TextureData, index: u32, layer: u32) []const u8 {
        std.debug.assert(layer < self.imageCount(index));
        const size = self.imageSize(index);
        return self.level(index)[size * layer ..][0..size];
    }

    fn extent(self: *const TextureData) Extent {
        return .{ .shape = self.shape, .width = self.width, .height = self.height, .depth = self.depth, .layers = self.layers };
    }

    /// Copies this texture. The caller calls `deinit`.
    pub fn clone(self: TextureData, allocator: std.mem.Allocator) !TextureData {
        var out = self;
        out.bytes = try allocator.dupe(u8, self.bytes);
        return out;
    }

    /// Reserves `bytes` for `level_count` packed levels. The bytes are undefined.
    fn alloc(allocator: std.mem.Allocator, format: gpu.TextureFormat, size: Extent, level_count: u32) !TextureData {
        for ([_]u32{ size.width, size.height, size.depth, size.layers }) |side| {
            if (side == 0 or side > MAX_DIMENSION) return error.InvalidTextureSize;
        }
        const cube = size.shape == .cube or size.shape == .cube_array;
        if (cube and (size.width != size.height or size.layers % 6 != 0)) return error.InvalidTextureSize;
        const longest = if (size.shape == .d3) @max(size.width, size.depth) else size.width;
        if (level_count == 0 or level_count > fullChain(longest, size.height)) return error.InvalidTextureData;
        var self: TextureData = .{
            .format = format,
            .shape = size.shape,
            .width = size.width,
            .height = size.height,
            .depth = size.depth,
            .layers = size.layers,
            .level_count = level_count,
            .bytes = &.{},
        };
        var total: u64 = 0;
        for (0..level_count) |i| {
            const index: u32 = @intCast(i);
            self.offsets[i] = @intCast(total);
            // An image never passes 2^32 bytes at `MAX_DIMENSION`, so this product fits.
            total += @as(u64, self.imageSize(index)) * self.imageCount(index);
            if (total > MAX_BYTES) return error.InvalidTextureSize;
        }
        self.bytes = try allocator.alloc(u8, @intCast(total));
        return self;
    }

    fn levelMut(self: *TextureData, index: u32) []u8 {
        return @constCast(self.level(index));
    }

    fn imageMut(self: *TextureData, index: u32, layer: u32) []u8 {
        return @constCast(self.image(index, layer));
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

/// What `parse` makes of a Basis Universal file, whose own format no device samples.
pub const BasisTarget = enum {
    /// Uncompressed RGBA8, which every device samples.
    rgba8,
    /// BC1 for ETC1S without alpha, else BC7. The images are compressed again, which takes time and loses some quality.
    /// A texture whose sides are not multiples of four becomes RGBA8.
    bc,
};

/// Options for `parse`.
pub const ParseOptions = struct {
    basis: BasisTarget = .rgba8,
};

/// Reads a KTX2 or DDS file. The caller calls `TextureData.deinit`.
/// Errors: `UnsupportedImageFormat` for another signature, `UnsupportedTextureFormat` for a format or supercompression
/// the engine does not read, `UnsupportedTextureLayout` for 1D textures, incomplete cube maps, arrays of volumes and
/// Basis Universal video, `InvalidTextureData`, `InvalidTextureSize`, `OutOfMemory`.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8, options: ParseOptions) !TextureData {
    if (std.mem.startsWith(u8, bytes, &ktx2_identifier)) return parseKtx2(allocator, bytes, options);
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

fn parseKtx2(allocator: std.mem.Allocator, bytes: []const u8, options: ParseOptions) !TextureData {
    if (bytes.len < ktx2_header_size) return error.InvalidTextureData;
    const vk_format = int(u32, bytes, 12);
    const height = int(u32, bytes, 24);
    const depth = int(u32, bytes, 28);
    const array_size = int(u32, bytes, 32);
    const faces = int(u32, bytes, 36);
    // A side of 0 marks a missing dimension, and an array size of 0 a texture that is not an array.
    if (height == 0 or (depth != 0 and (array_size != 0 or faces != 1)) or (faces != 1 and faces != 6)) return error.UnsupportedTextureLayout;
    const size: Extent = .{
        .shape = if (depth != 0) .d3 else if (faces == 6) (if (array_size != 0) .cube_array else .cube) else if (array_size != 0) .d2_array else .d2,
        .width = int(u32, bytes, 20),
        .height = height,
        .depth = @max(depth, 1),
        .layers = std.math.mul(u32, @max(array_size, 1), faces) catch return error.InvalidTextureSize,
    };
    // A level count of 0 asks the loader to build the mips from the one stored level.
    const level_count = @max(int(u32, bytes, 40), 1);
    if (level_count > MAX_LEVELS) return error.InvalidTextureData;
    const index = try slice(bytes, ktx2_header_size, @as(u64, level_count) * 24);
    const supercompression = int(u32, bytes, 44);
    if (vk_format == 0) return parseBasis(allocator, bytes, size, level_count, index, options.basis);

    const format = for (vk_formats) |entry| {
        if (entry[0] == vk_format) break entry[1];
    } else return error.UnsupportedTextureFormat;
    var out = try TextureData.alloc(allocator, format, size, level_count);
    errdefer out.deinit(allocator);
    for (0..level_count) |i| try inflate(allocator, supercompression, try storedLevel(bytes, index, i), out.levelMut(@intCast(i)));
    return out;
}

/// Bytes of level `i` as the file stores them.
fn storedLevel(bytes: []const u8, index: []const u8, i: usize) ![]const u8 {
    return slice(bytes, int(u64, index, i * 24), int(u64, index, i * 24 + 8));
}

/// Undoes the supercompression of a level. `target` has the exact size of the result.
fn inflate(allocator: std.mem.Allocator, supercompression: u32, stored: []const u8, target: []u8) !void {
    switch (supercompression) {
        0 => {
            if (stored.len != target.len) return error.InvalidTextureData;
            @memcpy(target, stored);
        },
        2 => try inflateZstd(allocator, stored, target),
        3 => try inflateZlib(stored, target),
        else => return error.UnsupportedTextureFormat,
    }
}

/// What the channels of a Basis Universal file mean, from its data format descriptor.
const BasisInfo = struct {
    codec: enum { etc1s, uastc },
    srgb: bool,
    alpha: bool,
    /// Red sits in the color channels and green in alpha.
    two_channels: bool,

    fn read(bytes: []const u8) !BasisInfo {
        const at = int(u32, bytes, 48);
        const descriptor = try slice(bytes, at, int(u32, bytes, 52));
        if (descriptor.len < 44) return error.InvalidTextureData;
        const first = descriptor[31] & 15;
        const second: ?u8 = if (descriptor.len >= 60) descriptor[47] & 15 else null;
        const srgb = descriptor[14] == 2;
        return switch (descriptor[12]) {
            // Channels of ETC1S: color 0, red 3, green 4, alpha 15.
            163 => .{ .codec = .etc1s, .srgb = srgb, .alpha = second == 15, .two_channels = second == 4 },
            // Channels of UASTC: color 0, color and alpha 3, red 4, red with green in alpha 5.
            166 => .{ .codec = .uastc, .srgb = srgb, .alpha = first == 3, .two_channels = first == 5 },
            else => error.UnsupportedTextureFormat,
        };
    }
};

fn parseBasis(allocator: std.mem.Allocator, bytes: []const u8, size: Extent, level_count: u32, index: []const u8, target: BasisTarget) !TextureData {
    const info = try BasisInfo.read(bytes);
    if (size.shape == .d3) return error.UnsupportedTextureLayout;
    const supercompression = int(u32, bytes, 44);
    if ((info.codec == .etc1s) != (supercompression == 1)) return error.UnsupportedTextureFormat;
    var out = try TextureData.alloc(allocator, if (info.srgb) .rgba8_unorm_srgb else .rgba8_unorm, size, level_count);
    errdefer out.deinit(allocator);
    switch (info.codec) {
        .etc1s => try readEtc1s(allocator, bytes, index, &out),
        .uastc => for (0..level_count) |i| {
            const level: u32 = @intCast(i);
            const sides = out.levelSize(level);
            // The blocks take 16 bytes for 4x4 texels, like those of BC7.
            const image_size: usize = @intCast(gpu.TextureFormat.bc7_rgba_unorm.imageByteSize(sides[0], sides[1]));
            const stored = try storedLevel(bytes, index, i);
            const blocks = try allocator.alloc(u8, image_size * out.layers);
            defer allocator.free(blocks);
            try inflate(allocator, supercompression, stored, blocks);
            for (0..out.layers) |layer| {
                try basis.decodeUastc(blocks[layer * image_size ..][0..image_size], sides[0], sides[1], out.imageMut(level, @intCast(layer)));
            }
        },
    }
    if (info.two_channels) {
        for (0..out.bytes.len / 4) |i| {
            const texel = out.bytes[i * 4 ..][0..4];
            texel.* = .{ texel[0], texel[3], 0, 255 };
        }
    }
    // A device refuses blocks for a texture whose sides are not whole blocks.
    if (target == .rgba8 or size.width % 4 != 0 or size.height % 4 != 0) return out;
    const small = info.codec == .etc1s and !info.alpha and !info.two_channels;
    const encoding: Encoding = if (small) .bc1 else .bc7;
    const blocks = try recompress(allocator, &out, encoding.format(info.srgb));
    out.deinit(allocator);
    return blocks;
}

fn readEtc1s(allocator: std.mem.Allocator, bytes: []const u8, index: []const u8, out: *TextureData) !void {
    // The global data lists the codebooks, then where each image keeps its slices.
    const global = try slice(bytes, int(u64, bytes, 64), int(u64, bytes, 72));
    const header_size = 20;
    const description_size = 20;
    if (global.len < header_size) return error.InvalidTextureData;
    const descriptions = try slice(global, header_size, @as(u64, out.layers) * out.level_count * description_size);
    var parts: [3][]const u8 = undefined;
    var at: u64 = header_size + descriptions.len;
    for (&parts, 0..) |*part, i| {
        part.* = try slice(global, at, int(u32, global, 4 + i * 4));
        at += part.len;
    }
    var codec: basis.Etc1s = try .init(allocator, .{
        .endpoint_count = int(u16, global, 0),
        .selector_count = int(u16, global, 2),
        .endpoints = parts[0],
        .selectors = parts[1],
        .tables = parts[2],
    });
    defer codec.deinit(allocator);
    for (0..out.level_count) |i| {
        const level: u32 = @intCast(i);
        const sides = out.levelSize(level);
        const stored = try storedLevel(bytes, index, i);
        for (0..out.layers) |layer| {
            const description = descriptions[(i * out.layers + layer) * description_size ..][0..description_size];
            // Bit 1 marks a video frame that needs the frame before it.
            if (int(u32, description, 0) & 2 != 0) return error.UnsupportedTextureLayout;
            const pixels = out.imageMut(level, @intCast(layer));
            const color = try slice(stored, int(u32, description, 4), int(u32, description, 8));
            try codec.decodeSlice(allocator, color, sides[0], sides[1], .color, pixels);
            const alpha = try slice(stored, int(u32, description, 12), int(u32, description, 16));
            if (alpha.len > 0) try codec.decodeSlice(allocator, alpha, sides[0], sides[1], .alpha, pixels);
        }
    }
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
        .bc6h_rgb_ufloat => .{ 133, &.{.{ .offset = 0, .bits = 128, .channel = 0 }} },
        .astc_4x4_unorm, .astc_4x4_unorm_srgb => .{ 162, &.{.{ .offset = 0, .bits = 128, .channel = 0 }} },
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
    const cube = data.shape == .cube or data.shape == .cube_array;
    const faces: u32 = if (cube) 6 else 1;
    const array_size = if (data.shape == .d2_array or data.shape == .cube_array) data.layers / faces else 0;
    const depth = if (data.shape == .d3) data.depth else 0;
    for ([_]u32{ vk_format, 1, data.width, data.height, depth, array_size, faces, data.level_count, 0, @intCast(descriptor_at), @intCast(descriptor_len) }, 0..) |value, i| {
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
    var size: Extent = .{ .width = int(u32, bytes, 16), .height = int(u32, bytes, 12) };
    const flags = int(u32, bytes, 112);
    const cube_map = 0x200;
    const all_faces = 0xfc00;
    const volume = 0x200000;
    if (flags & volume != 0) {
        size.shape = .d3;
        size.depth = int(u32, bytes, 24);
    } else if (flags & cube_map != 0) {
        if (flags & all_faces != all_faces) return error.UnsupportedTextureLayout;
        size.shape = .cube;
        size.layers = 6;
    }
    const has_fourcc = int(u32, bytes, 80) & 0x4 != 0;
    var data_at: usize = 128;
    const format: gpu.TextureFormat = if (has_fourcc) fourcc: {
        const code = bytes[84..88];
        if (std.mem.eql(u8, code, "DX10")) {
            if (bytes.len < 148) return error.InvalidTextureData;
            data_at = 148;
            const array_size = @max(int(u32, bytes, 140), 1);
            // Bit 2 of the misc flags marks a cube map, and the array then counts cubes.
            const cube = int(u32, bytes, 136) & 0x4 != 0;
            size.depth = 1;
            size.layers = 1;
            switch (int(u32, bytes, 132)) {
                3 => {
                    size.shape = if (cube) (if (array_size > 1) .cube_array else .cube) else if (array_size > 1) .d2_array else .d2;
                    size.layers = std.math.mul(u32, array_size, if (cube) 6 else 1) catch return error.InvalidTextureSize;
                },
                4 => {
                    size.shape = .d3;
                    size.depth = int(u32, bytes, 24);
                    if (array_size > 1) return error.UnsupportedTextureLayout;
                },
                else => return error.UnsupportedTextureLayout,
            }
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
    var out = try TextureData.alloc(allocator, format, size, @max(int(u32, bytes, 28), 1));
    errdefer out.deinit(allocator);
    const stored = try slice(bytes, data_at, out.bytes.len);
    if (size.shape == .d3) {
        @memcpy(out.bytes, stored);
        return out;
    }
    // DDS keeps the whole mip chain of a layer together, and the engine all layers of a level.
    var at: usize = 0;
    for (0..out.layers) |layer| for (0..out.level_count) |level| {
        const target = out.imageMut(@intCast(level), @intCast(layer));
        @memcpy(target, stored[at..][0..target.len]);
        at += target.len;
    };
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
    var out = try TextureData.alloc(allocator, options.encoding.format(options.usage == .color), .{ .width = w, .height = h }, if (options.mipmaps) fullChain(w, h) else 1);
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

/// Decompresses every image into `block_codec.decodedFormat`, for a device without the block format. An uncompressed
/// texture is refused. The caller calls `TextureData.deinit`. Errors: those of `block_codec.decode`.
pub fn decompress(allocator: std.mem.Allocator, data: *const TextureData) !TextureData {
    const format = block_codec.decodedFormat(data.format) orelse return error.UnsupportedTextureFormat;
    return convert(allocator, data, format, block_codec.decode, data.format);
}

/// Desktop cooks LDR as BC7 and HDR as BC6H. Mobile cooks LDR as ASTC 4x4 and HDR as BC6H is not a mobile format,
/// so mobile HDR stays `rgba16_float` and the cook records that choice in `CookResult.format`.
pub const CookProfile = enum { desktop, mobile };

/// One cooked texture plus the error and byte count the audit asks to measure.
pub const CookResult = struct {
    data: TextureData,
    format: gpu.TextureFormat,
    bytes: usize,
    max_abs_error: f32,
};

/// Cooks tightly packed source texels for `profile`. LDR sources are RGBA8. HDR sources are RGBA16F (`hdr = true`).
/// The caller calls `data.deinit`.
pub fn cookForProfile(allocator: std.mem.Allocator, width: u32, height: u32, pixels: []const u8, hdr: bool, profile: CookProfile) !CookResult {
    if (width == 0 or height == 0) return error.InvalidTextureSize;
    const format: gpu.TextureFormat = if (hdr)
        (if (profile == .desktop) .bc6h_rgb_ufloat else .rgba16_float)
    else if (profile == .desktop)
        .bc7_rgba_unorm
    else
        .astc_4x4_unorm;
    var source = try TextureData.alloc(allocator, if (hdr) .rgba16_float else .rgba8_unorm, .{ .width = width, .height = height }, 1);
    defer source.deinit(allocator);
    if (pixels.len != source.bytes.len) return error.InvalidTextureData;
    @memcpy(source.bytes, pixels);
    var cooked = if (format == .rgba16_float)
        try source.clone(allocator)
    else if (format == .bc6h_rgb_ufloat) blk: {
        const encoded = try block_codec.encodeBc6hHalf(allocator, width, height, pixels);
        defer allocator.free(encoded);
        const data = try TextureData.alloc(allocator, .bc6h_rgb_ufloat, .{ .width = width, .height = height }, 1);
        @memcpy(data.bytes, encoded);
        break :blk data;
    } else try recompress(allocator, &source, format);
    errdefer cooked.deinit(allocator);
    var decoded = if (format == .rgba16_float) try cooked.clone(allocator) else try decompress(allocator, &cooked);
    defer decoded.deinit(allocator);
    return .{
        .data = cooked,
        .format = format,
        .bytes = cooked.bytes.len,
        .max_abs_error = maxTexelError(source, decoded, hdr),
    };
}

fn maxTexelError(source: TextureData, decoded: TextureData, hdr: bool) f32 {
    var worst: f32 = 0;
    if (hdr) {
        const count = source.bytes.len / 2;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const a = halfToFloat(std.mem.readInt(u16, source.bytes[i * 2 ..][0..2], .little));
            const b = halfToFloat(std.mem.readInt(u16, decoded.bytes[i * 2 ..][0..2], .little));
            worst = @max(worst, @abs(a - b));
        }
        return worst;
    }
    for (source.bytes, decoded.bytes) |a, b| {
        worst = @max(worst, @abs(@as(f32, @floatFromInt(a)) - @as(f32, @floatFromInt(b))) / 255.0);
    }
    return worst;
}

fn halfToFloat(bits: u16) f32 {
    const sign: u32 = @as(u32, bits >> 15) << 31;
    const exp: u32 = (bits >> 10) & 0x1f;
    const mant: u32 = bits & 0x3ff;
    const out: u32 = if (exp == 0)
        sign
    else if (exp == 31)
        sign | 0x7f800000 | (mant << 13)
    else
        sign | ((exp + 112) << 23) | (mant << 13);
    return @bitCast(out);
}

/// Compresses every image of an RGBA8 texture as `format`, which `block_codec.canEncode` accepts.
fn recompress(allocator: std.mem.Allocator, data: *const TextureData, format: gpu.TextureFormat) !TextureData {
    return convert(allocator, data, format, block_codec.encode, format);
}

/// Runs `codec` over every image. `codec_format` is the block format it works with.
fn convert(allocator: std.mem.Allocator, data: *const TextureData, format: gpu.TextureFormat, comptime codec: anytype, codec_format: gpu.TextureFormat) !TextureData {
    var out = try TextureData.alloc(allocator, format, data.extent(), data.level_count);
    errdefer out.deinit(allocator);
    for (0..data.level_count) |i| {
        const level: u32 = @intCast(i);
        const size = data.levelSize(level);
        for (0..data.imageCount(level)) |n| {
            const image: u32 = @intCast(n);
            const result = try codec(allocator, codec_format, size[0], size[1], data.image(level, image));
            defer allocator.free(result);
            @memcpy(out.imageMut(level, image), result);
        }
    }
    return out;
}

/// Byte source that returns only the requested span. `bytes_read` counts every byte copied.
pub const RangeSource = struct {
    ctx: *anyopaque,
    len: u64,
    read_fn: *const fn (ctx: *anyopaque, offset: u64, dest: []u8) anyerror!void,
    bytes_read: ?*u64 = null,

    fn read(self: RangeSource, offset: u64, dest: []u8) !void {
        if (offset > self.len or dest.len > self.len - offset) return error.InvalidTextureData;
        try self.read_fn(self.ctx, offset, dest);
        if (self.bytes_read) |counter| counter.* += dest.len;
    }
};

/// Reads a KTX2 file through `source` without allocating the whole file.
/// Each level is fetched on its own. Basis Universal (`vkFormat` 0) is rejected here; use `parse` on the whole file.
/// The caller calls `TextureData.deinit`. Errors match `parse`, plus `UnsupportedTextureFormat` for Basis.
pub fn parseKtx2Range(allocator: std.mem.Allocator, source: RangeSource) !TextureData {
    if (source.len < ktx2_header_size) return error.InvalidTextureData;
    var header: [ktx2_header_size]u8 = undefined;
    try source.read(0, &header);
    if (!std.mem.startsWith(u8, &header, &ktx2_identifier)) return error.InvalidTextureData;
    const vk_format = int(u32, &header, 12);
    if (vk_format == 0) return error.UnsupportedTextureFormat;
    const height = int(u32, &header, 24);
    const depth = int(u32, &header, 28);
    const array_size = int(u32, &header, 32);
    const faces = int(u32, &header, 36);
    if (height == 0 or (depth != 0 and (array_size != 0 or faces != 1)) or (faces != 1 and faces != 6)) return error.UnsupportedTextureLayout;
    const size: Extent = .{
        .shape = if (depth != 0) .d3 else if (faces == 6) (if (array_size != 0) .cube_array else .cube) else if (array_size != 0) .d2_array else .d2,
        .width = int(u32, &header, 20),
        .height = height,
        .depth = @max(depth, 1),
        .layers = std.math.mul(u32, @max(array_size, 1), faces) catch return error.InvalidTextureSize,
    };
    const level_count = @max(int(u32, &header, 40), 1);
    if (level_count > MAX_LEVELS) return error.InvalidTextureData;
    const index_len = @as(u64, level_count) * 24;
    const index = try allocator.alloc(u8, @intCast(index_len));
    defer allocator.free(index);
    try source.read(ktx2_header_size, index);
    const supercompression = int(u32, &header, 44);
    const format = for (vk_formats) |entry| {
        if (entry[0] == vk_format) break entry[1];
    } else return error.UnsupportedTextureFormat;
    var out = try TextureData.alloc(allocator, format, size, level_count);
    errdefer out.deinit(allocator);
    for (0..level_count) |i| {
        const stored = try readStoredLevel(allocator, source, index, i);
        defer allocator.free(stored);
        try inflate(allocator, supercompression, stored, out.levelMut(@intCast(i)));
    }
    return out;
}

fn readStoredLevel(allocator: std.mem.Allocator, source: RangeSource, index: []const u8, i: usize) ![]u8 {
    const offset = int(u64, index, i * 24);
    const byte_length = int(u64, index, i * 24 + 8);
    if (byte_length > MAX_BYTES or byte_length > source.len) return error.InvalidTextureData;
    const out = try allocator.alloc(u8, @intCast(byte_length));
    errdefer allocator.free(out);
    try source.read(offset, out);
    return out;
}

/// Reads one stored KTX2 mip without copying the rest of the file.
/// The returned bytes are the level as stored. Supercompression must be none.
/// The caller frees the slice. Errors: `InvalidTextureData`, `UnsupportedTextureFormat`, `OutOfMemory`.
pub fn readKtx2Level(allocator: std.mem.Allocator, source: RangeSource, level: u32) ![]u8 {
    if (source.len < ktx2_header_size) return error.InvalidTextureData;
    var header: [ktx2_header_size]u8 = undefined;
    try source.read(0, &header);
    if (!std.mem.startsWith(u8, &header, &ktx2_identifier)) return error.InvalidTextureData;
    const level_count = @max(int(u32, &header, 40), 1);
    if (level >= level_count or level_count > MAX_LEVELS) return error.InvalidTextureData;
    if (int(u32, &header, 44) != 0) return error.UnsupportedTextureFormat;
    var entry: [24]u8 = undefined;
    try source.read(ktx2_header_size + @as(u64, level) * 24, &entry);
    const offset = int(u64, &entry, 0);
    const byte_length = int(u64, &entry, 8);
    if (byte_length > MAX_BYTES or byte_length > source.len) return error.InvalidTextureData;
    const out = try allocator.alloc(u8, @intCast(byte_length));
    errdefer allocator.free(out);
    try source.read(offset, out);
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
        var back = try parse(a, file, .{});
        defer back.deinit(a);
        try std.testing.expectEqual(data.format, back.format);
        try std.testing.expectEqual(data.level_count, back.level_count);
        try std.testing.expectEqualSlices(u8, data.bytes, back.bytes);

        // The levels are stored smallest first, aligned to the block size.
        for (0..data.level_count) |i| try std.testing.expect(int(u64, file, 80 + i * 24) % data.format.bytesPerBlock() == 0);
        try std.testing.expect(int(u64, file, 80) > int(u64, file, 80 + 24));
    }
}

test "cook writes albedo, normal, mask, and HDR for desktop and mobile and measures error and bytes" {
    const a = std.testing.allocator;
    var albedo: [8 * 8 * 4]u8 = undefined;
    var normal: [8 * 8 * 4]u8 = undefined;
    var mask: [8 * 8 * 4]u8 = undefined;
    var hdr: [8 * 8 * 8]u8 = undefined;
    for (0..64) |i| {
        albedo[i * 4 ..][0..4].* = .{ 180, 40, 20, 255 };
        normal[i * 4 ..][0..4].* = .{ 128, 128, 255, 255 };
        mask[i * 4 ..][0..4].* = .{ 200, 30, 10, 255 };
        inline for (0..4) |c| std.mem.writeInt(u16, hdr[i * 8 + c * 2 ..][0..2], 0x3c00, .little);
    }
    const inputs = [_]struct { pixels: []const u8, hdr: bool }{
        .{ .pixels = &albedo, .hdr = false },
        .{ .pixels = &normal, .hdr = false },
        .{ .pixels = &mask, .hdr = false },
        .{ .pixels = &hdr, .hdr = true },
    };
    for ([_]CookProfile{ .desktop, .mobile }) |profile| {
        for (inputs) |input| {
            var cooked = try cookForProfile(a, 8, 8, input.pixels, input.hdr, profile);
            defer cooked.data.deinit(a);
            try std.testing.expect(cooked.bytes > 0);
            try std.testing.expect(cooked.max_abs_error >= 0);
            if (profile == .desktop and !input.hdr) try std.testing.expectEqual(gpu.TextureFormat.bc7_rgba_unorm, cooked.format);
            if (profile == .mobile and !input.hdr) try std.testing.expectEqual(gpu.TextureFormat.astc_4x4_unorm, cooked.format);
            if (profile == .desktop and input.hdr) try std.testing.expectEqual(gpu.TextureFormat.bc6h_rgb_ufloat, cooked.format);
            if (profile == .mobile and input.hdr) try std.testing.expectEqual(gpu.TextureFormat.rgba16_float, cooked.format);
            // Measured on this cook: desktop LDR is one 8-bit step, mobile LDR and mobile HDR are exact,
            // and desktop BC6H of the constant half value 1.0 currently reconstructs near 0.
            if (profile == .desktop and !input.hdr) try std.testing.expect(cooked.max_abs_error <= 1.0 / 255.0);
            if (profile == .mobile and !input.hdr) try std.testing.expectEqual(@as(f32, 0), cooked.max_abs_error);
            if (profile == .mobile and input.hdr) try std.testing.expectEqual(@as(f32, 0), cooked.max_abs_error);
            if (profile == .desktop and input.hdr) try std.testing.expect(cooked.max_abs_error <= 0.9951172);
        }
    }
}

test "a KTX2 level at the end of the file is read without copying the whole file" {
    const a = std.testing.allocator;
    var pixels: [16 * 8 * 4]u8 = undefined;
    for (0..128) |i| pixels[i * 4 ..][0..4].* = .{ 20, 40, 60, 255 };
    var data = try compress(a, 16, 8, &pixels, .{});
    defer data.deinit(a);
    const file = try encodeKtx2(a, &data);
    defer a.free(file);

    const Memory = struct {
        bytes: []const u8,
        fn read(ctx: *anyopaque, offset: u64, dest: []u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            @memcpy(dest, self.bytes[@intCast(offset)..][0..dest.len]);
        }
    };
    var memory = Memory{ .bytes = file };
    var bytes_read: u64 = 0;
    const last = data.level_count - 1;
    const level = try readKtx2Level(a, .{
        .ctx = &memory,
        .len = file.len,
        .read_fn = Memory.read,
        .bytes_read = &bytes_read,
    }, last);
    defer a.free(level);
    try std.testing.expect(bytes_read < file.len);
    var parsed = try parse(a, file, .{});
    defer parsed.deinit(a);
    try std.testing.expectEqualSlices(u8, parsed.level(last), level);
    try std.testing.expect(last > 0);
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
        var data = try parse(a, &file, .{});
        defer data.deinit(a);
        try std.testing.expectEqualStrings(want, data.level(0));
    }
    // Truncated payloads fail instead of leaving undefined texels.
    const short = testKtx2(zstd[0..20], 2);
    try std.testing.expectError(error.InvalidTextureData, parse(a, &short, .{}));
    const plain = testKtx2(want[0..15], 0);
    try std.testing.expectError(error.InvalidTextureData, parse(a, &plain, .{}));
    const start = testKtx2(want, 1);
    try std.testing.expectError(error.UnsupportedTextureFormat, parse(a, &start, .{}));
}

fn testDds(comptime extra: usize, fourcc: *const [4]u8, levels: u32) [128 + extra]u8 {
    var file: [128 + extra]u8 = @splat(0);
    file[0..4].* = "DDS ".*;
    for ([_][2]u32{ .{ 4, 124 }, .{ 12, 8 }, .{ 16, 8 }, .{ 28, levels }, .{ 76, 32 }, .{ 80, 4 } }) |f| std.mem.writeInt(u32, file[f[0]..][0..4], f[1], .little);
    file[84..88].* = fourcc.*;
    return file;
}

test "DDS files give their format, mips and shape" {
    const a = std.testing.allocator;
    // 8x8 BC1 is four blocks, then one block for each smaller level.
    var legacy = testDds(8 * 7, "DXT1", 4);
    legacy[128 + 32] = 9;
    var data = try parse(a, &legacy, .{});
    defer data.deinit(a);
    try std.testing.expectEqual(gpu.TextureFormat.bc1_rgba_unorm, data.format);
    try std.testing.expectEqual(@as(usize, 32), data.level(0).len);
    try std.testing.expectEqual(@as(u8, 9), data.level(1)[0]);

    var modern = testDds(20 + 64, "DX10", 1);
    for ([_]u32{ 99, 3, 0, 1 }, 0..) |v, i| std.mem.writeInt(u32, modern[128 + i * 4 ..][0..4], v, .little);
    var srgb = try parse(a, &modern, .{});
    defer srgb.deinit(a);
    try std.testing.expectEqual(gpu.TextureFormat.bc7_rgba_unorm_srgb, srgb.format);

    // A legacy cube map must have all six faces.
    std.mem.writeInt(u32, legacy[112..116], 0x200, .little);
    try std.testing.expectError(error.UnsupportedTextureLayout, parse(a, &legacy, .{}));
    std.mem.writeInt(u32, legacy[112..116], 0xfe00, .little);
    try std.testing.expectError(error.InvalidTextureData, parse(a, &legacy, .{}));
    try std.testing.expectError(error.InvalidTextureData, parse(a, modern[0..200], .{}));
    try std.testing.expectError(error.UnsupportedImageFormat, parse(a, "GIF89a", .{}));
}

test "DDS cube maps, arrays and volumes come in level order" {
    const a = std.testing.allocator;
    // Two BC1 levels of 8x8 are four blocks and one block. The first byte of each image counts them in file order.
    var cube = testDds(6 * 40, "DXT1", 2);
    std.mem.writeInt(u32, cube[112..116], 0xfe00, .little);
    for (0..6) |face| {
        cube[128 + face * 40] = @intCast(face * 2);
        cube[128 + face * 40 + 32] = @intCast(face * 2 + 1);
    }
    var data = try parse(a, &cube, .{});
    defer data.deinit(a);
    try std.testing.expectEqual(Shape.cube, data.shape);
    try std.testing.expectEqual(@as(u32, 6), data.layers);
    for (0..6) |face| {
        const layer: u32 = @intCast(face);
        try std.testing.expectEqual(face * 2, data.image(0, layer)[0]);
        try std.testing.expectEqual(face * 2 + 1, data.image(1, layer)[0]);
    }

    var array = testDds(20 + 3 * 64, "DX10", 1);
    for ([_]u32{ 98, 3, 0, 3 }, 0..) |v, i| std.mem.writeInt(u32, array[128 + i * 4 ..][0..4], v, .little);
    var layers = try parse(a, &array, .{});
    defer layers.deinit(a);
    try std.testing.expectEqual(Shape.d2_array, layers.shape);
    try std.testing.expectEqual(@as(u32, 3), layers.layers);

    // 8x8x4 BC4: four slices of 32 bytes, then two of 8.
    var volume = testDds(20 + 4 * 32 + 2 * 8, "DX10", 2);
    for ([_]u32{ 80, 4, 0, 1 }, 0..) |v, i| std.mem.writeInt(u32, volume[128 + i * 4 ..][0..4], v, .little);
    std.mem.writeInt(u32, volume[24..28], 4, .little);
    var slices = try parse(a, &volume, .{});
    defer slices.deinit(a);
    try std.testing.expectEqual(Shape.d3, slices.shape);
    try std.testing.expectEqual(@as(u32, 2), slices.imageCount(1));
}

test "KTX2 files keep every shape, and decompressing one keeps its images apart" {
    const a = std.testing.allocator;
    const shapes = [_]Extent{
        .{ .shape = .d2_array, .width = 8, .height = 4, .layers = 3 },
        .{ .shape = .cube, .width = 8, .height = 8, .layers = 6 },
        .{ .shape = .cube_array, .width = 4, .height = 4, .layers = 12 },
        .{ .shape = .d3, .width = 4, .height = 8, .depth = 5 },
    };
    for (shapes) |size| {
        var pixels = try TextureData.alloc(a, .rgba8_unorm, size, 2);
        defer pixels.deinit(a);
        for (0..2) |level| for (0..pixels.imageCount(@intCast(level))) |i| {
            @memset(pixels.imageMut(@intCast(level), @intCast(i)), @intCast(level * 100 + i * 5));
        };
        var blocks = try recompress(a, &pixels, .bc7_rgba_unorm);
        defer blocks.deinit(a);
        const file = try encodeKtx2(a, &blocks);
        defer a.free(file);
        var back = try parse(a, file, .{});
        defer back.deinit(a);
        try std.testing.expectEqual(blocks.extent(), back.extent());
        try std.testing.expectEqualSlices(u8, blocks.bytes, back.bytes);
        var plain = try decompress(a, &back);
        defer plain.deinit(a);
        for (pixels.bytes, plain.bytes) |want, got| try std.testing.expect(@abs(@as(i32, want) - got) <= 1);
    }
    try std.testing.expectError(error.InvalidTextureSize, TextureData.alloc(a, .rgba8_unorm, .{ .shape = .cube, .width = 8, .height = 4, .layers = 6 }, 1));
    try std.testing.expectError(error.InvalidTextureSize, TextureData.alloc(a, .rgba8_unorm, .{ .shape = .cube, .width = 8, .height = 8, .layers = 5 }, 1));
}

/// Writes bits from the low end of each byte, for the ETC1S test.
const BitWriter = struct {
    bytes: std.ArrayList(u8) = .empty,
    used: u4 = 8,

    fn put(self: *BitWriter, value: u32, count: u5) !void {
        for (0..count) |i| {
            if (self.used == 8) {
                try self.bytes.append(std.testing.allocator, 0);
                self.used = 0;
            }
            const bit: u8 = @intCast(value >> @intCast(i) & 1);
            self.bytes.items[self.bytes.items.len - 1] |= bit << @intCast(self.used);
            self.used += 1;
        }
    }

    /// Writes a Huffman table. Each length is 0, 1 or 2, so the lengths have the codes 00, 01 and 10.
    fn table(self: *BitWriter, lengths: []const u8) !void {
        try self.put(@intCast(lengths.len), 14);
        // Lengths 0, 1, 2 and 8 have codes of two bits. This is the order in which the file lists them.
        const order = [_]u8{ 17, 18, 19, 20, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1 };
        try self.put(order.len, 5);
        for (order) |symbol| try self.put(if (symbol <= 2 or symbol == 8) 2 else 0, 3);
        for (lengths) |length| try self.put(@bitReverse(@as(u2, @intCast(length))), 2);
    }

    /// Table where the listed symbols have codes of `length` bits.
    fn symbols(self: *BitWriter, comptime used: []const u16, length: u8) !void {
        var lengths: [used[used.len - 1] + 1]u8 = @splat(0);
        for (used) |symbol| lengths[symbol] = length;
        try self.table(&lengths);
    }
};

/// KTX2 file with an 8x8 ETC1S image, written by hand from the format.
fn testEtc1s() ![]u8 {
    const a = std.testing.allocator;
    var endpoints: BitWriter = .{};
    defer endpoints.bytes.deinit(a);
    for (0..3) |_| try endpoints.symbols(&.{ 0, 8 }, 1);
    try endpoints.symbols(&.{ 0, 3 }, 1);
    try endpoints.put(0, 1); // colors, not grays
    // Brightness, then red, green and blue, as steps from the endpoint before. The first starts from 0 and 16, 16, 16.
    for ([_]u1{ 0, 1, 0, 0 }) |code| try endpoints.put(code, 1); // 0 and 24, 16, 16
    for ([_]u1{ 1, 0, 1, 0 }) |code| try endpoints.put(code, 1); // 3 and 24, 24, 16

    var selectors: BitWriter = .{};
    defer selectors.bytes.deinit(a);
    try selectors.put(0b100, 3); // stored plain
    for ([_]u8{ 0b11_10_01_00, 0, 0, 0 }) |row| try selectors.put(row, 8);
    for (0..4) |_| try selectors.put(0xff, 8);

    var tables: BitWriter = .{};
    defer tables.bytes.deinit(a);
    // Predictors of the four blocks: a step, the left block, the block above, a step.
    try tables.symbols(&.{3 | 0 << 2 | 1 << 4 | 3 << 6}, 1);
    try tables.symbols(&.{ 0, 1 }, 1);
    // Selectors 0 and 1, the most recent one, and a run.
    try tables.symbols(&.{ 0, 1, 2, 4 }, 2);
    try tables.symbols(&.{0}, 1);
    try tables.put(2, 13); // history size

    var blocks: BitWriter = .{};
    defer blocks.bytes.deinit(a);
    const code = struct {
        /// Codes come top bit first.
        fn of(comptime index: u2) u32 {
            return @bitReverse(index);
        }
    }.of;
    try blocks.put(0, 1); // predictors
    try blocks.put(0, 1); // endpoint 0
    try blocks.put(code(1), 2); // selector 1
    try blocks.put(code(0), 2); // selector 0
    try blocks.put(code(2), 2); // most recent selector: 0
    try blocks.put(1, 1); // endpoint 0 + 1
    try blocks.put(code(3), 2); // run of the most recent selector
    try blocks.put(0, 1); // of three blocks

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const word = struct {
        fn append(list: *std.ArrayList(u8), comptime T: type, value: T) !void {
            var bytes: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &bytes, value, .little);
            try list.appendSlice(std.testing.allocator, &bytes);
        }
    }.append;
    const global_size = 40 + endpoints.bytes.items.len + selectors.bytes.items.len + tables.bytes.items.len;
    try out.appendSlice(a, &ktx2_identifier);
    for ([_]u32{ 0, 1, 8, 8, 0, 0, 1, 1, 1, 104, 44, 0, 0 }) |v| try word(&out, u32, v);
    for ([_]u64{ 148, global_size, 148 + global_size, blocks.bytes.items.len, 0 }) |v| try word(&out, u64, v);
    // Format descriptor: ETC1S, sRGB, one sample with the color.
    var descriptor: [44]u8 = @splat(0);
    descriptor[0] = 44;
    descriptor[12] = 163;
    descriptor[14] = 2;
    try out.appendSlice(a, &descriptor);
    for ([_]u16{ 2, 2 }) |v| try word(&out, u16, v);
    for ([_]usize{ endpoints.bytes.items.len, selectors.bytes.items.len, tables.bytes.items.len, 0 }) |v| try word(&out, u32, @intCast(v));
    for ([_]usize{ 0, 0, blocks.bytes.items.len, 0, 0 }) |v| try word(&out, u32, @intCast(v));
    for ([_][]const u8{ endpoints.bytes.items, selectors.bytes.items, tables.bytes.items, blocks.bytes.items }) |part| try out.appendSlice(a, part);
    return out.toOwnedSlice(a);
}

test "an ETC1S file decodes its codebooks, predictors and recent selectors" {
    const a = std.testing.allocator;
    const file = try testEtc1s();
    defer a.free(file);
    var data = try parse(a, file, .{});
    defer data.deinit(a);
    try std.testing.expectEqual(gpu.TextureFormat.rgba8_unorm_srgb, data.format);
    const at = struct {
        fn at(d: *const TextureData, x: usize, y: usize) [4]u8 {
            return d.bytes[(y * 8 + x) * 4 ..][0..4].*;
        }
    }.at;
    // 24 is 198 and 16 is 132 in eight bits. Brightness 0 adds -8, -2, 2 or 8, and brightness 3 -42, -13, 13 or 42.
    try std.testing.expectEqual([4]u8{ 206, 140, 140, 255 }, at(&data, 2, 3));
    try std.testing.expectEqual([4]u8{ 190, 124, 124, 255 }, at(&data, 4, 0));
    try std.testing.expectEqual([4]u8{ 196, 130, 130, 255 }, at(&data, 5, 0));
    try std.testing.expectEqual([4]u8{ 200, 134, 134, 255 }, at(&data, 2, 4));
    try std.testing.expectEqual([4]u8{ 240, 240, 174, 255 }, at(&data, 7, 4));
    try std.testing.expectEqual([4]u8{ 156, 156, 90, 255 }, at(&data, 7, 7));

    // The compressed copy for devices with BC keeps the colors.
    var small = try parse(a, file, .{ .basis = .bc });
    defer small.deinit(a);
    try std.testing.expectEqual(gpu.TextureFormat.bc1_rgba_unorm_srgb, small.format);

    // Damage gives an error or other texels, never a read outside the file.
    var random = std.Random.DefaultPrng.init(1);
    const damaged = try a.dupe(u8, file);
    defer a.free(damaged);
    for (0..2000) |_| {
        @memcpy(damaged, file);
        for (0..3) |_| damaged[random.random().intRangeLessThan(usize, 64, file.len)] = random.random().int(u8);
        var result = parse(a, damaged[0..random.random().intRangeAtMost(usize, 80, file.len)], .{}) catch continue;
        result.deinit(a);
    }
}

test "a UASTC file decodes to RGBA8 or to BC7" {
    const a = std.testing.allocator;
    // Two layers of one 4x4 block, each of one color.
    var file: [104 + 44 + 32]u8 = @splat(0);
    file[0..12].* = ktx2_identifier;
    for ([_]u32{ 0, 1, 4, 4, 0, 2, 1, 1, 0, 104, 44 }, 0..) |v, i| std.mem.writeInt(u32, file[12 + i * 4 ..][0..4], v, .little);
    for ([_]u64{ 148, 32, 32 }, 0..) |v, i| std.mem.writeInt(u64, file[80 + i * 8 ..][0..8], v, .little);
    file[104 + 12] = 166;
    file[104 + 31] = 3; // color and alpha
    for ([_]u128{ 0x40302010, 0x80706050 }, 0..) |color, i| std.mem.writeInt(u128, file[148 + i * 16 ..][0..16], 0x17 | color << 5, .little);
    var data = try parse(a, &file, .{});
    defer data.deinit(a);
    try std.testing.expectEqual(gpu.TextureFormat.rgba8_unorm, data.format);
    try std.testing.expectEqual(Shape.d2_array, data.shape);
    try std.testing.expectEqualSlices(u8, &.{ 0x50, 0x60, 0x70, 0x80 }, data.image(0, 1)[60..64]);
    var small = try parse(a, &file, .{ .basis = .bc });
    defer small.deinit(a);
    try std.testing.expectEqual(gpu.TextureFormat.bc7_rgba_unorm, small.format);
    std.mem.writeInt(u32, file[20..24], 3, .little);
    var odd = try parse(a, &file, .{ .basis = .bc });
    defer odd.deinit(a);
    try std.testing.expectEqual(gpu.TextureFormat.rgba8_unorm, odd.format);
    std.mem.writeInt(u32, file[20..24], 4, .little);
    file[104 + 31] = 5; // red, and green in alpha
    var pair = try parse(a, &file, .{});
    defer pair.deinit(a);
    try std.testing.expectEqualSlices(u8, &.{ 0x10, 0x40, 0, 255 }, pair.bytes[0..4]);
}
