//! Streaming KTX2 load through `AssetService.loadUri`.

const std = @import("std");
const testing = std.testing;
const assets = @import("assets");
const graphics = @import("graphics");

const GuardSource = struct {
    inner: *assets.MemoryAssetSource,
    whole_reads: u32 = 0,
    max_range: usize = 0,
    range_bytes: u64 = 0,

    fn descriptor(self: *GuardSource) assets.AssetSourceDescriptor {
        return .{
            .id = "guard",
            .scheme = "project",
            .priority = 100,
            .vtable = &vtable,
            .context = @ptrCast(self),
        };
    }

    const vtable = assets.AssetSourceVTable{
        .read = readImpl,
        .length = lengthImpl,
        .read_range = readRangeImpl,
    };

    fn readImpl(ctx: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *GuardSource = @ptrCast(@alignCast(ctx));
        self.whole_reads += 1;
        return assets.MemoryAssetSource.vtable.read(@ptrCast(self.inner), allocator, path);
    }

    fn lengthImpl(ctx: *anyopaque, path: []const u8) anyerror!u64 {
        const self: *GuardSource = @ptrCast(@alignCast(ctx));
        return assets.MemoryAssetSource.vtable.length.?(@ptrCast(self.inner), path);
    }

    fn readRangeImpl(ctx: *anyopaque, path: []const u8, offset: u64, dest: []u8, cancel: ?assets.sources.CancelFn, cancel_ctx: ?*anyopaque) anyerror!void {
        const self: *GuardSource = @ptrCast(@alignCast(ctx));
        self.max_range = @max(self.max_range, dest.len);
        self.range_bytes += dest.len;
        return assets.MemoryAssetSource.vtable.read_range.?(@ptrCast(self.inner), path, offset, dest, cancel, cancel_ctx);
    }
};

test "KTX2 load reads the index and the mip at the end of the file without a whole-file allocation" {
    const a = testing.allocator;
    var pixels: [16 * 8 * 4]u8 = undefined;
    for (0..128) |i| pixels[i * 4 ..][0..4].* = .{ 20, 40, 60, 255 };
    var encoded_src = try graphics.texture_data.compress(a, 16, 8, &pixels, .{});
    defer encoded_src.deinit(a);
    const file = try graphics.texture_data.encodeKtx2(a, &encoded_src);
    defer a.free(file);

    var memory = assets.MemoryAssetSource.init(a);
    defer memory.deinit();
    try memory.put("textures/atlas.ktx2", file);
    var guard = GuardSource{ .inner = &memory };

    var svc = assets.AssetService.init(a);
    defer svc.deinit();
    try svc.registerSource(guard.descriptor());
    try graphics.texture_stream.register(&svc);

    const handle = try svc.loadUri("project://textures/atlas.ktx2");
    try testing.expectEqual(@as(u32, 0), guard.whole_reads);
    try testing.expect(guard.range_bytes > 0);
    try testing.expect(guard.max_range < file.len);

    const loaded = svc.getTyped(graphics.texture_stream.Ktx2Texture, handle).?;
    try testing.expectEqual(encoded_src.level_count, loaded.data.level_count);
    try testing.expectEqualSlices(u8, encoded_src.level(0), loaded.data.level(0));

    const Reader = struct {
        guard: *GuardSource,
        fn read(ctx: *anyopaque, offset: u64, dest: []u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try GuardSource.readRangeImpl(@ptrCast(self.guard), "textures/atlas.ktx2", offset, dest, null, null);
        }
    };
    var reader = Reader{ .guard = &guard };
    var bytes_read: u64 = 0;
    const last = encoded_src.level_count - 1;
    const mip = try graphics.texture_data.readKtx2Level(a, .{
        .ctx = &reader,
        .len = file.len,
        .read_fn = Reader.read,
        .bytes_read = &bytes_read,
    }, last);
    defer a.free(mip);
    try testing.expect(bytes_read < file.len);
    try testing.expectEqualSlices(u8, encoded_src.level(last), mip);
    try testing.expectEqual(@as(u32, 0), guard.whole_reads);
    try testing.expect(last > 0);
}
