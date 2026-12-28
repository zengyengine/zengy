//! KTX2 asset loader that reads the level index and each mip through source ranges.
//!
//! Register it for `.ktx2`. When the source implements `readRange`, `AssetService.loadUri` does not
//! allocate the whole file. A source without ranges still delivers the whole file to the same loader.

const std = @import("std");
const assets = @import("assets");
const texture_data = @import("texture_data.zig");

/// Registers the streaming KTX2 loader on `svc`.
pub fn register(svc: *assets.AssetService) !void {
    try svc.registerLoader(.{
        .id = "official.graphics.ktx2",
        .extension = ".ktx2",
        .vtable = &vtable,
    });
}

const vtable = assets.AssetLoaderVTable{
    .load = load,
    .streams = true,
};

/// Loaded KTX2 texture. `data` is owned by the asset service until the asset unloads.
pub const Ktx2Texture = struct {
    data: texture_data.TextureData,
};

fn destroyTexture(allocator: std.mem.Allocator, erased: *anyopaque) void {
    const tex: *Ktx2Texture = @ptrCast(@alignCast(erased));
    tex.data.deinit(allocator);
    allocator.destroy(tex);
}

fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
    var data = if (source.len > 0)
        try texture_data.parse(ctx.allocator, source, .{})
    else
        try parseRanges(ctx);
    errdefer data.deinit(ctx.allocator);

    const tex = try ctx.allocator.create(Ktx2Texture);
    tex.* = .{ .data = data };
    errdefer {
        tex.data.deinit(ctx.allocator);
        ctx.allocator.destroy(tex);
    }
    try ctx.setPrimaryTyped(Ktx2Texture, "texture/ktx2", tex.*);
    ctx.primary_typed_destroy = destroyTexture;
    // `setPrimaryTyped` copied the struct. The allocation above owned the only `data` bytes, and the copy
    // now owns them. Drop the temporary without freeing those bytes twice.
    ctx.allocator.destroy(tex);
}

fn parseRanges(ctx: *assets.AssetLoadContext) !texture_data.TextureData {
    const Reader = struct {
        ctx: *assets.AssetLoadContext,
        fn read(raw: *anyopaque, offset: u64, dest: []u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.ctx.readSourceRange(offset, dest);
        }
    };
    var reader = Reader{ .ctx = ctx };
    return texture_data.parseKtx2Range(ctx.allocator, .{
        .ctx = &reader,
        .len = ctx.source_len,
        .read_fn = Reader.read,
    });
}
