//! Asset processor that turns PNG and JPEG images into block-compressed KTX2 textures when assets are cooked.
//!
//! Register one processor for each asset kind that holds images:
//!
//! ```zig
//! const albedo: texture_processor.CompressOptions = .{ .usage = .color };
//! try asset_service.registerProcessor(texture_processor.processor("texture/albedo", &albedo));
//! ```
//!
//! The cooked asset keeps its kind. `graphics.createTextureFromImage` reads both the source and the cooked bytes.

const std = @import("std");
const assets = @import("assets");
const image_decode = @import("image_decode.zig");
const texture_data = @import("texture_data.zig");

pub const CompressOptions = texture_data.CompressOptions;

const vtable: assets.AssetProcessorVTable = .{ .process = process };

/// Processor for assets of `kind`. `options` must outlive the registration. KTX2 and DDS input is kept unchanged.
pub fn processor(kind: []const u8, options: *const CompressOptions) assets.AssetProcessorDescriptor {
    return .{
        .id = "official.graphics.texture_compressor",
        .target_kind = kind,
        // The options change the output, so they are part of the version that the cook cache key reads.
        .version = 1 + (@as(u32, @backingInt(options.usage)) << 8 | @as(u32, @backingInt(options.encoding)) << 16 | @as(u32, @intFromBool(options.mipmaps)) << 24),
        .vtable = &vtable,
        .context = @constCast(options),
    };
}

fn process(ctx: *anyopaque, allocator: std.mem.Allocator, kind: []const u8, input: []const u8) anyerror!assets.AssetArtifact {
    const options: *const CompressOptions = @ptrCast(@alignCast(ctx));
    const kind_copy = try allocator.dupe(u8, kind);
    errdefer allocator.free(kind_copy);
    if (texture_data.isContainer(input)) return .{ .kind = kind_copy, .bytes = try allocator.dupe(u8, input) };
    const image = try image_decode.decodeImage(allocator, input);
    defer image.deinit(allocator);
    var data = try texture_data.compress(allocator, image.width, image.height, image.pixels, options.*);
    defer data.deinit(allocator);
    return .{ .kind = kind_copy, .bytes = try texture_data.encodeKtx2(allocator, &data) };
}
