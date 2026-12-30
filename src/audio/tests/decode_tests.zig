//! Headless regression tests for content-sniffed audio decoding.

const std = @import("std");
const testing = std.testing;
const decode = @import("audio_decode");
const fixtures = @import("decode_fixtures.zig");

fn expectDecoded(bytes: []const u8, channels: u16, sample_rate: u32) !decode.DecodedAudio {
    var decoded = try decode.decode(testing.allocator, bytes);
    errdefer decoded.deinit();
    try testing.expectEqual(channels, decoded.channels);
    try testing.expectEqual(sample_rate, decoded.sample_rate);
    try testing.expect(decoded.frameCount() > 0);
    try testing.expectEqual(decoded.frameCount() * channels, decoded.samples.len);
    var peak: f32 = 0;
    for (decoded.samples) |sample| {
        try testing.expect(std.math.isFinite(sample));
        peak = @max(peak, @abs(sample));
    }
    try testing.expect(peak > 0.01);
    return decoded;
}

test "detect identifies supported containers from content" {
    try testing.expectEqual(decode.Container.wav, decode.detect(&fixtures.wav_pcm_s16).?);
    try testing.expectEqual(decode.Container.wav, decode.detect(&fixtures.wav_float32).?);
    try testing.expectEqual(decode.Container.ogg_vorbis, decode.detect(&fixtures.ogg_vorbis).?);
    try testing.expectEqual(decode.Container.flac, decode.detect(&fixtures.flac).?);
    try testing.expectEqual(decode.Container.mp3, decode.detect(&fixtures.mp3).?);
    try testing.expect(decode.detect("not audio") == null);
    try testing.expect(decode.detect("OggS Opus stream that is not vorbis!!!!") == null);
}

test "decode WAV integer PCM and IEEE float to finite samples" {
    var pcm = try expectDecoded(&fixtures.wav_pcm_s16, 1, 8000);
    defer pcm.deinit();
    try testing.expectEqual(@as(usize, 8), pcm.frameCount());

    var floats = try expectDecoded(&fixtures.wav_float32, 1, 8000);
    defer floats.deinit();
    try testing.expectEqual(@as(usize, 8), floats.frameCount());
}

test "decode Ogg Vorbis, FLAC, and MP3 fixtures" {
    var ogg = try expectDecoded(&fixtures.ogg_vorbis, 1, 8000);
    defer ogg.deinit();
    var flac = try expectDecoded(&fixtures.flac, 1, 8000);
    defer flac.deinit();
    var mp3 = try expectDecoded(&fixtures.mp3, 1, 8000);
    defer mp3.deinit();
}

test "unsupported and corrupt audio bytes fail without samples" {
    try testing.expectError(error.UnsupportedAudioFormat, decode.decode(testing.allocator, "RIFF....AVI "));
    try testing.expectError(error.UnsupportedAudioFormat, decode.decode(testing.allocator, &.{}));

    try testing.expectError(error.InvalidAudioData, decode.decode(testing.allocator, fixtures.ogg_vorbis[0..64]));

    try testing.expectError(error.InvalidAudioData, decode.decode(testing.allocator, fixtures.flac[0..16]));
    try testing.expectError(error.InvalidAudioData, decode.decode(testing.allocator, fixtures.mp3[0..24]));

    var wav_bytes = fixtures.wav_pcm_s16;
    wav_bytes[0] = 'X';
    try testing.expectError(error.UnsupportedAudioFormat, decode.decode(testing.allocator, &wav_bytes));

    const truncated_wav = fixtures.wav_pcm_s16[0..20];
    try testing.expectError(error.InvalidAudioData, decode.decode(testing.allocator, truncated_wav));
}

test "decoding to WAV keeps the Vorbis samples" {
    var decoded = try decode.decode(testing.allocator, &fixtures.ogg_vorbis);
    defer decoded.deinit();
    const wav = try decode.decodeToWav(testing.allocator, &fixtures.ogg_vorbis);
    defer decode.freeBytes(testing.allocator, wav);
    try testing.expectEqual(decode.Container.wav, decode.detect(wav).?);
    var round_trip = try decode.decode(testing.allocator, wav);
    defer round_trip.deinit();
    try testing.expectEqual(decoded.channels, round_trip.channels);
    try testing.expectEqual(decoded.sample_rate, round_trip.sample_rate);
    try testing.expectEqualSlices(f32, decoded.samples, round_trip.samples);
}

test "detect finds MP3 without a tag or after stray bytes, and FLAC after a tag" {
    const frames = fixtures.mp3[45..];
    try testing.expectEqual(decode.Container.mp3, decode.detect(frames).?);
    const padded = [_]u8{ 0, 1, 2, 3 } ++ fixtures.mp3[45..].*;
    try testing.expectEqual(decode.Container.mp3, decode.detect(&padded).?);
    var decoded = try expectDecoded(&padded, 1, 8000);
    decoded.deinit();

    const tagged = fixtures.mp3[0..45].* ++ fixtures.flac;
    try testing.expectEqual(decode.Container.flac, decode.detect(&tagged).?);
    var flac = try expectDecoded(&tagged, 1, 8000);
    flac.deinit();

    try testing.expect(decode.detect("\xff\xfe\x41\x00\x42\x00") == null); // UTF-16 text
    try testing.expect(decode.detect("\xff\xe3\x00\x00") == null);
}

/// Offset of the last page of the Ogg fixture.
const last_page = 2636;

fn resealPage(page: []u8) void {
    @memset(page[22..26], 0);
    std.mem.writeInt(u32, page[22..26], decode.OggCrc.hash(page), .little);
}

test "damaged and cut-off Ogg pages are rejected" {
    var ogg = fixtures.ogg_vorbis;
    try testing.expectEqualStrings("OggS", ogg[last_page..][0..4]);
    ogg[last_page + 40] ^= 0x10;
    try testing.expectError(error.InvalidAudioData, decode.decode(testing.allocator, &ogg));
    try testing.expectError(error.InvalidAudioData, decode.decode(testing.allocator, fixtures.ogg_vorbis[0 .. ogg.len - 1]));
    try testing.expectError(error.InvalidAudioData, decode.decode(testing.allocator, fixtures.ogg_vorbis[0 .. last_page + 10]));
    // Only the headers: valid pages without audio.
    try testing.expectError(error.InvalidAudioData, decode.decode(testing.allocator, fixtures.ogg_vorbis[0..last_page]));
}

test "data after the end of an Ogg stream is ignored" {
    const chained = fixtures.ogg_vorbis ++ fixtures.ogg_vorbis;
    var decoded = try expectDecoded(&chained, 1, 8000);
    defer decoded.deinit();
    try testing.expectEqual(@as(usize, 64), decoded.frameCount());
}

test "a forged Ogg length does not size the allocation" {
    var ogg = fixtures.ogg_vorbis;
    std.mem.writeInt(u64, ogg[last_page + 6 ..][0..8], 0x7fff_ffff_ffff_ffff, .little);
    resealPage(ogg[last_page..]);
    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    if (decode.decode(counter.allocator(), &ogg)) |result| {
        var decoded = result;
        decoded.deinit();
    } else |err| try testing.expectEqual(error.InvalidAudioData, err);
    try testing.expect(counter.allocated_bytes <= 64 * 1024);
}

test "a forged MP3 frame count does not size the allocation" {
    var mp3 = fixtures.mp3;
    const info = std.mem.find(u8, &mp3, "Info").?;
    @memset(mp3[info + 8 ..][0..8], 0xff); // frame and byte counts
    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    if (decode.decode(counter.allocator(), &mp3)) |result| {
        var decoded = result;
        try testing.expect(decoded.frameCount() < 4096);
        decoded.deinit();
    } else |err| try testing.expectEqual(error.InvalidAudioData, err);
    try testing.expect(counter.allocated_bytes <= 64 * 1024);
}

test "FLAC length must match its header and fit the limit" {
    try testing.expectError(error.InvalidAudioData, decode.decode(testing.allocator, fixtures.flac[0 .. fixtures.flac.len - 20]));
    var flac = fixtures.flac;
    flac[21] |= 0x0f;
    @memset(flac[22..26], 0xff);
    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    try testing.expectError(error.AudioTooLong, decode.decode(counter.allocator(), &flac));
    try testing.expectEqual(@as(usize, 0), counter.allocated_bytes);
}

/// Builds a mono 16-bit WAV with `frames` frames.
fn makeWav(frames: u32) ![]u8 {
    const wav = try testing.allocator.alloc(u8, 44 + frames * 2);
    @memset(wav, 0x11);
    @memcpy(wav[0..36], fixtures.wav_pcm_s16[0..36]);
    std.mem.writeInt(u32, wav[4..8], 36 + frames * 2, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], frames * 2, .little);
    return wav;
}

test "output grows with the stream and stops at the limit" {
    for ([_]u32{ 4096, 4097, 20000 }) |frames| {
        const wav = try makeWav(frames);
        defer testing.allocator.free(wav);
        var decoded = try decode.decodeLimited(testing.allocator, wav, frames);
        defer decoded.deinit();
        try testing.expectEqual(@as(usize, frames), decoded.frameCount());
        try testing.expectError(error.AudioTooLong, decode.decodeLimited(testing.allocator, wav, frames - 1));
    }
    try testing.expectError(error.AudioTooLong, decode.decodeLimited(testing.allocator, &fixtures.ogg_vorbis, 63));
    try testing.expectError(error.AudioTooLong, decode.decodeLimited(testing.allocator, &fixtures.mp3, 100));
    try testing.expectError(error.AudioTooLong, decode.decodeLimited(testing.allocator, &fixtures.mp3, 0));
}

test "mutated Ogg and MP3 data stays within the output limit" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    for (0..200) |_| {
        var ogg = fixtures.ogg_vorbis;
        for (0..4) |_| ogg[random.intRangeLessThan(usize, 100, last_page)] ^= random.int(u8);
        resealPage(ogg[58..last_page]);
        var mp3 = fixtures.mp3;
        for (0..16) |_| mp3[random.intRangeLessThan(usize, 45, mp3.len)] ^= random.int(u8);
        for ([_][]const u8{ &ogg, &mp3 }) |bytes| {
            if (decode.decodeLimited(testing.allocator, bytes, 8192)) |result| {
                var decoded = result;
                defer decoded.deinit();
                try testing.expect(decoded.samples.len <= 8192);
            } else |err| try testing.expect(err == error.InvalidAudioData or err == error.AudioTooLong);
        }
    }
}

test "allocation failures while decoding leak nothing" {
    const wav = try makeWav(10000);
    defer testing.allocator.free(wav);
    const run = struct {
        fn run(allocator: std.mem.Allocator, bytes: []const u8) !void {
            var decoded = try decode.decode(allocator, bytes);
            decoded.deinit();
        }
    }.run;
    try testing.checkAllAllocationFailures(testing.allocator, run, .{wav});
}

fn appendPage(out: *std.ArrayList(u8), flags: u8, granule: u64, seq: u32, segments: []const u8, body: []const u8) !void {
    const start = out.items.len;
    try out.appendSlice(testing.allocator, fixtures.ogg_vorbis[0..27]);
    try out.appendSlice(testing.allocator, segments);
    try out.appendSlice(testing.allocator, body);
    const page = out.items[start..];
    page[5] = flags;
    std.mem.writeInt(u64, page[6..14], granule, .little);
    std.mem.writeInt(u32, page[18..22], seq, .little);
    page[26] = @intCast(segments.len);
    resealPage(page);
}

test "an Ogg comment header that spans pages is accepted" {
    const fixture: []const u8 = &fixtures.ogg_vorbis;
    const segments = fixture[58 + 27 ..][0..11];
    const setup = fixture[58 + 27 + 11 + 64 .. last_page];
    const comment = try testing.allocator.alloc(u8, 255 * 255 + 100);
    defer testing.allocator.free(comment);
    @memset(comment, 0);
    @memcpy(comment[0..7], "\x03vorbis");

    var ogg: std.ArrayList(u8) = .empty;
    defer ogg.deinit(testing.allocator);
    try ogg.appendSlice(testing.allocator, fixture[0..58]);
    const full: [255]u8 = @splat(255);
    // No packet ends on this page, so its granule position is -1.
    try appendPage(&ogg, 0, std.math.maxInt(u64), 1, &full, comment[0 .. 255 * 255]);
    var rest: [11]u8 = segments.*;
    rest[0] = 100;
    const body = try std.mem.concat(testing.allocator, u8, &.{ comment[255 * 255 ..], setup });
    defer testing.allocator.free(body);
    try appendPage(&ogg, 1, 0, 2, &rest, body);
    try appendPage(&ogg, 4, 64, 3, fixture[last_page + 27 ..][0..fixture[last_page + 26]], fixture[last_page + 27 + @as(usize, fixture[last_page + 26]) ..]);

    var decoded = try expectDecoded(ogg.items, 1, 8000);
    defer decoded.deinit();
    try testing.expectEqual(@as(usize, 64), decoded.frameCount());
}
