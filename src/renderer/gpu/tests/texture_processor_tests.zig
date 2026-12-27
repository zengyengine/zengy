//! Tests of the texture compressor as an asset processor (`src/renderer/gpu/texture_processor.zig`).

const std = @import("std");
const testing = std.testing;
const assets = @import("assets");
const graphics = @import("graphics");

const Importer = struct {
    fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
        return .{ .kind = try allocator.dupe(u8, "texture/albedo"), .bytes = try allocator.dupe(u8, raw) };
    }
};

test "cooking an image gives a compressed KTX2 texture and the options are part of the cache key" {
    const a = testing.allocator;
    const pixels: [8 * 8 * 4]u8 = @splat(255);
    const png = try graphics.image_encode.encodePngRgba8(a, 8, 8, &pixels);
    defer a.free(png);

    var svc = assets.AssetService.init(a);
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "png", .extension = ".png", .import_fn = Importer.import });
    const handle = try svc.loadFromBytes("project://white.png", png);

    var keys: [2]u64 = undefined;
    for ([_]graphics.texture_processor.CompressOptions{ .{}, .{ .encoding = .bc1 } }, &keys) |options, *key| {
        var desc = graphics.texture_processor.processor("texture/albedo", &options);
        desc.owner_id = 3;
        try svc.registerProcessor(desc);
        defer _ = svc.unregisterProcessorsByOwner(3);
        key.* = try svc.cookCacheKey(a, handle);

        const cooked = try svc.cookAsset(a, handle);
        defer a.free(cooked);
        var container = try assets.CookedAsset.loadCooked(a, cooked);
        defer container.deinit(a);
        try testing.expectEqualStrings("texture/albedo", container.kind);
        var data = try graphics.texture_data.parse(a, container.payload, .{});
        defer data.deinit(a);
        try testing.expectEqual(if (options.encoding == .bc1) graphics.gpu.TextureFormat.bc1_rgba_unorm_srgb else .bc7_rgba_unorm_srgb, data.format);
        try testing.expectEqual(@as(u32, 4), data.level_count);
    }
    try testing.expect(keys[0] != keys[1]);
}
