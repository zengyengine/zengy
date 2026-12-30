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

test "float WAV wrapper round-trips decoded Vorbis samples" {
    var decoded = try decode.decode(testing.allocator, &fixtures.ogg_vorbis);
    defer decoded.deinit();
    const wav = try decode.encodeFloatWav(testing.allocator, &decoded);
    defer testing.allocator.free(wav);
    try testing.expectEqual(decode.Container.wav, decode.detect(wav).?);
    var round_trip = try decode.decode(testing.allocator, wav);
    defer round_trip.deinit();
    try testing.expectEqual(decoded.channels, round_trip.channels);
    try testing.expectEqual(decoded.sample_rate, round_trip.sample_rate);
    try testing.expectEqual(decoded.samples.len, round_trip.samples.len);
    try testing.expectEqualSlices(f32, decoded.samples, round_trip.samples);
}
