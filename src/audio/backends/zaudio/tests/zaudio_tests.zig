//! Tests for `official.audio.zaudio` (`src/audio/backends/zaudio`).

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const audio = @import("audio");
const zaudio = @import("zaudio");
const audio_zaudio = @import("audio_zaudio");
const fixtures = @import("decode_fixtures");

test "zaudio module descriptor and miniaudio decoder work cleanly" {
    const desc = audio_zaudio.module().descriptor;
    try testing.expectEqualStrings("official.audio.zaudio", desc.id);

    // Minimal valid 44-byte silent PCM WAV (1 channel, 8000Hz, 8-bit, 4 samples).
    const tiny_wav = [_]u8{
        'R',  'I',  'F', 'F', 40,   0,    0,   0,
        'W',  'A',  'V', 'E', 'f',  'm',  't', ' ',
        16,   0,    0,   0,   1,    0,    1,   0,
        0x40, 0x1F, 0,   0,   0x40, 0x1F, 0,   0,
        1,    0,    8,   0,   'd',  'a',  't', 'a',
        4,    0,    0,   0,   128,  128,  128, 128,
    };

    zaudio.init(testing.allocator);
    defer zaudio.deinit();

    const decoder = try zaudio.Decoder.createFromMemory(
        &tiny_wav,
        tiny_wav.len,
        zaudio.Decoder.Config.initDefault(),
    );
    defer decoder.destroy();
}

test "zaudio loads WAV, float WAV, Ogg Vorbis, FLAC, and MP3 and rejects corrupt bytes" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(audio.module());
    try app.registerModule(audio_zaudio.module());
    try app.initialize();
    defer app.shutdown();

    const svc = app.resources.get(audio.AudioService).?;
    const wav = try svc.loadFromBytes(&fixtures.wav_pcm_s16, .auto);
    const wav_f32 = try svc.loadFromBytes(&fixtures.wav_float32, .wav);
    const ogg = try svc.loadFromBytes(&fixtures.ogg_vorbis, .flac);
    const flac = try svc.loadFromBytes(&fixtures.flac, .auto);
    const mp3 = try svc.loadFromBytes(&fixtures.mp3, .mp3);
    try testing.expect(svc.unloadSource(wav));
    try testing.expect(svc.unloadSource(wav_f32));
    try testing.expect(svc.unloadSource(ogg));
    try testing.expect(svc.unloadSource(flac));
    try testing.expect(svc.unloadSource(mp3));

    try testing.expectError(error.UnsupportedAudioFormat, svc.loadFromBytes("not an audio container", .auto));
    try testing.expectError(error.InvalidAudioData, svc.loadFromBytes(fixtures.ogg_vorbis[0..48], .ogg));
    try testing.expectError(error.InvalidAudioData, svc.loadFromBytes(fixtures.flac[0..12], .auto));
}
