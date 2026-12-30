//! Content-sniffed audio decoding for playback providers.
//!
//! Recognizes WAV, Ogg Vorbis, FLAC, and MP3 from the byte stream and decodes
//! them to interleaved `f32` samples. Raw `pcm_f32` is not a container and is
//! handled by the playback backend. Unsupported or corrupt input returns an error.

const std = @import("std");
const c = @import("decode_native");

/// Container identified from encoded bytes.
pub const Container = enum {
    wav,
    ogg_vorbis,
    flac,
    mp3,
};

/// Interleaved float samples owned by the caller.
pub const DecodedAudio = struct {
    allocator: std.mem.Allocator,
    samples: []f32,
    channels: u16,
    sample_rate: u32,

    /// Releases the decoded sample buffer.
    pub fn deinit(self: *DecodedAudio) void {
        self.allocator.free(self.samples);
        self.* = undefined;
    }

    /// Number of sample frames in `samples`.
    pub fn frameCount(self: *const DecodedAudio) usize {
        if (self.channels == 0) return 0;
        return self.samples.len / self.channels;
    }
};

/// Returns the container when `bytes` starts with a supported signature.
pub fn detect(bytes: []const u8) ?Container {
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE")) return .wav;
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "fLaC")) return .flac;
    if (isOggVorbis(bytes)) return .ogg_vorbis;
    if (isMp3(bytes)) return .mp3;
    return null;
}

/// Decodes a supported container to interleaved `f32` samples.
///
/// The format hint is ignored except that callers must not pass raw PCM here.
/// Corrupt or truncated input returns `error.InvalidAudioData`. Bytes that do
/// not match a supported container return `error.UnsupportedAudioFormat`.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !DecodedAudio {
    const container = detect(bytes) orelse return error.UnsupportedAudioFormat;
    var native: c.ZengyDecodedAudio = undefined;
    const status = switch (container) {
        .ogg_vorbis => c.zengy_decode_vorbis(bytes.ptr, bytes.len, &native),
        .wav, .flac, .mp3 => c.zengy_decode_miniaudio(bytes.ptr, bytes.len, &native),
    };
    if (status == c.ZENGY_DECODE_OOM) return error.OutOfMemory;
    if (status != c.ZENGY_DECODE_OK) return error.InvalidAudioData;
    defer c.zengy_decoded_free(&native);

    const channels: u16 = @intCast(native.channels);
    const frames: usize = @intCast(native.frames);
    const sample_count = std.math.mul(usize, frames, channels) catch return error.InvalidAudioData;
    if (native.samples == null or sample_count == 0) return error.InvalidAudioData;

    const samples = try allocator.alloc(f32, sample_count);
    errdefer allocator.free(samples);
    const source = native.samples[0..sample_count];
    for (source, samples) |sample, *dst| {
        if (!std.math.isFinite(sample)) return error.InvalidAudioData;
        dst.* = sample;
    }
    return .{
        .allocator = allocator,
        .samples = samples,
        .channels = channels,
        .sample_rate = native.sample_rate,
    };
}

/// Wraps interleaved `f32` samples in a little-endian IEEE float WAV.
/// Used by providers that play encoded bytes through a decoder that accepts WAV.
pub fn encodeFloatWav(allocator: std.mem.Allocator, decoded: *const DecodedAudio) ![]u8 {
    if (decoded.channels == 0 or decoded.sample_rate == 0 or decoded.samples.len == 0) return error.InvalidAudioData;
    const data_bytes = std.math.mul(usize, decoded.samples.len, @sizeOf(f32)) catch return error.InvalidAudioData;
    if (data_bytes > std.math.maxInt(u32) - 36) return error.InvalidAudioData;
    const bytes = try allocator.alloc(u8, 44 + data_bytes);
    errdefer allocator.free(bytes);

    const block_align: u16 = decoded.channels * 4;
    const byte_rate: u32 = decoded.sample_rate * block_align;
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], @intCast(36 + data_bytes), .little);
    @memcpy(bytes[8..12], "WAVE");
    @memcpy(bytes[12..16], "fmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 3, .little); // IEEE float
    std.mem.writeInt(u16, bytes[22..24], decoded.channels, .little);
    std.mem.writeInt(u32, bytes[24..28], decoded.sample_rate, .little);
    std.mem.writeInt(u32, bytes[28..32], byte_rate, .little);
    std.mem.writeInt(u16, bytes[32..34], block_align, .little);
    std.mem.writeInt(u16, bytes[34..36], 32, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], @intCast(data_bytes), .little);
    @memcpy(bytes[44..], std.mem.sliceAsBytes(decoded.samples));
    return bytes;
}

fn isOggVorbis(bytes: []const u8) bool {
    if (bytes.len < 16 or !std.mem.eql(u8, bytes[0..4], "OggS")) return false;
    const window = bytes[0..@min(bytes.len, 128)];
    return std.mem.indexOf(u8, window, "\x01vorbis") != null;
}

fn isMp3(bytes: []const u8) bool {
    if (bytes.len >= 3 and std.mem.eql(u8, bytes[0..3], "ID3")) return true;
    if (bytes.len < 2) return false;
    // MPEG audio frame sync: 11 set bits, and a layer other than reserved.
    if (bytes[0] != 0xff or (bytes[1] & 0xe0) != 0xe0) return false;
    const layer = (bytes[1] >> 1) & 0x03;
    return layer != 0;
}
